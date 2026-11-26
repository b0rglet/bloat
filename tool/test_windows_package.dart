import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import 'lib/native_license_sources.dart';
import 'lib/fixture_entrypoints.dart';
import 'package_windows.dart';

Uint8List image({int machine = 0x8664, String? dependency}) {
  final bytes = Uint8List(2048), data = ByteData(2048);
  void word(int at, int value) => data.setUint16(at, value, Endian.little);
  void dword(int at, int value) => data.setUint32(at, value, Endian.little);
  word(0, 0x5a4d);
  dword(0x3c, 128);
  dword(128, 0x4550);
  word(132, machine);
  word(134, 1);
  word(148, 240);
  word(152, 0x20b);
  dword(260, 16); // NumberOfRvaAndSizes.
  dword(404, 4096);
  dword(408, 1536);
  dword(412, 512);
  if (dependency != null) {
    dword(272, 4096);
    dword(276, 40);
    dword(524, 4152);
  }
  bytes.setAll(0, data.buffer.asUint8List());
  if (dependency != null) bytes.setAll(568, dependency.codeUnits);
  return bytes;
}

Uint8List aot({int machine = 62}) {
  final bytes = Uint8List(256), data = ByteData(256);
  bytes.setAll(0, [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1]);
  data.setUint16(16, 3, Endian.little);
  data.setUint16(18, machine, Endian.little);
  data.setUint32(20, 1, Endian.little);
  data.setUint64(32, 64, Endian.little);
  data.setUint16(52, 64, Endian.little);
  data.setUint16(54, 56, Endian.little);
  data.setUint16(56, 1, Endian.little);
  data.setUint32(64, 1, Endian.little); // PT_LOAD
  data.setUint32(68, 5, Endian.little); // readable + executable
  data.setUint64(72, 128, Endian.little);
  data.setUint64(96, 128, Endian.little);
  data.setUint64(104, 128, Endian.little);
  bytes.setRange(16, bytes.length, data.buffer.asUint8List(), 16);
  return bytes;
}

void main() {
  test('fixture detection preserves complete raw binary marker boundaries', () {
    for (final marker in fixtureMarkers) {
      final bytes = utf8.encode(marker);
      expect(containsFixtureEntrypoint(bytes), isTrue);
      expect(containsFixtureEntrypoint([...bytes, 0, 0xff]), isTrue);
      expect(containsFixtureEntrypoint([0xff, 0, ...bytes]), isTrue);
    }
    for (final bytes in [
      <int>[],
      [0xff, 0xfe, 0],
      utf8.encode('normal Bloat application BLOAT_SYNC_READY BLOAT_SCALE'),
    ]) {
      expect(containsFixtureEntrypoint(bytes), isFalse);
    }
  });
  test('Windows paths reject traversal, device names and ambiguous names', () {
    for (final name in [
      '../escape',
      '/absolute',
      'C:/drive',
      'data/alt:stream',
      r'data\backslash',
      'data/CON.txt',
      'data/NUL',
      'data/COM1.bin',
      'data/trailing.',
      'data/trailing ',
      'data//empty',
      'data/../escape',
    ]) {
      expect(
        () => validateWindowsBundlePath(name),
        throwsA(isA<WindowsPackageFailure>()),
      );
    }
    validateWindowsBundlePath('data/flutter_assets/font with spaces.ttf');
  });
  test('Flutter Windows AOT is bounded ELF64, independent of PE DLLs', () {
    expect(inspectWindowsAot(aot()), 62);
    expect(inspectWindowsAot(aot(machine: 183)), 183);
    for (final bytes in [
      image(),
      aot(machine: 3),
      Uint8List.sublistView(aot(), 0, 100),
    ]) {
      expect(
        () => inspectWindowsAot(bytes),
        throwsA(isA<WindowsPackageFailure>()),
      );
    }
    for (final at in [32, 72, 96]) {
      final bytes = aot();
      ByteData.sublistView(bytes)
          .setUint64(at, 0x7fffffffffffffff, Endian.little);
      expect(
        () => inspectWindowsAot(bytes),
        throwsA(isA<WindowsPackageFailure>()),
      );
    }
    final dataOnly = aot();
    ByteData.sublistView(dataOnly).setUint32(68, 4, Endian.little);
    expect(
      () => inspectWindowsAot(dataOnly),
      throwsA(isA<WindowsPackageFailure>()),
    );
  });
  test('PE parsing reads native machines and bounded imports', () {
    expect(inspectWindowsImage(image()).machine, 0x8664);
    expect(inspectWindowsImage(image(machine: 0xaa64)).machine, 0xaa64);
    expect(inspectWindowsImage(image(dependency: 'VCRUNTIME140.dll')).imports, [
      'vcruntime140.dll',
    ]);
    for (final size in [0, 1, 63, 128, 200, 430]) {
      expect(
        () => inspectWindowsImage(Uint8List.sublistView(image(), 0, size)),
        throwsA(isA<WindowsPackageFailure>()),
      );
    }
    final truncated = image(dependency: 'vcruntime140.dll');
    ByteData.sublistView(truncated).setUint32(524, 0xffffffff, Endian.little);
    expect(
      () => inspectWindowsImage(truncated),
      throwsA(isA<WindowsPackageFailure>()),
    );
    expect(
      () => inspectWindowsImage(image(dependency: '../foreign.dll')),
      throwsA(isA<WindowsPackageFailure>()),
    );
  });
  group('bundle audit', () {
    late Directory root;
    late Directory repositoryRoot;
    late Map<String, dynamic> lock;
    late Map<String, dynamic> inventory;
    Future<void> publishLicenses({
      Map<String, dynamic>? noticeChanges,
      Map<String, dynamic>? sourceInventory,
    }) async {
      final inventoryText = jsonEncode(inventory);
      final inventoryFile = File(
        '${repositoryRoot.path}/licenses/native/inventory.json',
      );
      await inventoryFile.parent.create(recursive: true);
      await inventoryFile.writeAsString(inventoryText);
      final archive = Archive()
        ..addFile(
          ArchiveFile.string(
            'inventory.json',
            jsonEncode(sourceInventory ?? inventory),
          ),
        )
        ..addFile(
          ArchiveFile.string('README.txt', 'Synthetic source fixture.'),
        );
      final artifacts = {
        'notices.json': utf8.encode(
          jsonEncode({
            'schema': 2,
            'targets': inventory['targets'],
            'cargo_lock_sha256': inventory['cargo_lock_sha256'],
            'licenses': [
              {
                'packages': ['synthetic 1.0'],
                'text': 'Synthetic license.',
              },
            ],
            ...?noticeChanges,
          }),
        ),
        'mpl-sources.zip': ZipEncoder().encode(archive),
      };
      for (final entry in artifacts.entries) {
        for (final base in [
          '${repositoryRoot.path}/apps/bloat/assets/licenses',
          '${root.path}/data/flutter_assets/assets/licenses',
        ]) {
          final file = File('$base/${entry.key}');
          await file.parent.create(recursive: true);
          await file.writeAsBytes(entry.value);
        }
      }
    }

    Future<Map<String, Object>> audit([String architecture = 'x86_64']) =>
        auditWindowsBundle(
          root,
          architecture,
          lock,
          repositoryRoot: repositoryRoot,
        );
    setUp(() async {
      root = await Directory.systemTemp.createTemp(
        'bloat-windows-package-test-',
      );
      repositoryRoot = await Directory.systemTemp.createTemp(
        'bloat-windows-package-repository-',
      );
      final cargoLock = File(
        '${repositoryRoot.path}/packages/bloat_matrix/rust/Cargo.lock',
      );
      await cargoLock.parent.create(recursive: true);
      await cargoLock.writeAsString('Synthetic Cargo.lock fixture.\n');
      inventory = {
        'schema': 2,
        'checkout_inputs_sha256': {
          for (final path in nativeLicenseCheckoutInputs) path: null,
        },
        'targets': ['aarch64-pc-windows-msvc', 'x86_64-pc-windows-msvc'],
        'cargo_lock_sha256': sha256
            .convert(await cargoLock.readAsBytes())
            .toString(),
        'packages': <Object>[],
      };
      for (final name in [
        'bloat.exe',
        'flutter_windows.dll',
        'bloat_core.dll',
      ]) {
        final file = File('${root.path}/$name');
        await file.parent.create(recursive: true);
        await file.writeAsBytes(image());
      }
      await Directory('${root.path}/data').create();
      await File('${root.path}/data/app.so').writeAsBytes(aot());
      await File('${root.path}/data/icudtl.dat').writeAsBytes([1]);
      await Directory('${root.path}/data/flutter_assets').create();
      await File('${root.path}/data/flutter_assets/AssetManifest.bin')
          .writeAsBytes([1]);
      lock = {
        'release': 'synthetic',
        'files': {
          'x86_64-pc-windows-msvc/bloat_core.dll': sha256
              .convert(image())
              .toString(),
        },
      };
      await publishLicenses();
    });
    tearDown(() async {
      await root.delete(recursive: true);
      await repositoryRoot.delete(recursive: true);
    });
    for (final arch in ['x86_64', 'arm64']) {
      test(
        '$arch rejects every known fixture family in a valid AOT image',
        () async {
          final peMachine = arch == 'arm64' ? 0xaa64 : 0x8664;
          final aotMachine = arch == 'arm64' ? 183 : 62;
          for (final name in [
            'bloat.exe',
            'bloat_core.dll',
            'flutter_windows.dll',
          ]) {
            await File('${root.path}/$name')
                .writeAsBytes(image(machine: peMachine));
          }
          final triple = arch == 'arm64'
              ? 'aarch64-pc-windows-msvc'
              : 'x86_64-pc-windows-msvc';
          lock['files'] = {
            '$triple/bloat_core.dll': sha256
                .convert(image(machine: peMachine))
                .toString(),
          };
          for (final marker in fixtureMarkers) {
            final bytes = aot(machine: aotMachine);
            bytes.setAll(128, utf8.encode(marker));
            await File('${root.path}/data/app.so').writeAsBytes(bytes);
            await expectLater(
              audit(arch),
              throwsA(
                isA<WindowsPackageFailure>().having(
                  (error) => error.message,
                  'message',
                  contains('fixture entry point'),
                ),
              ),
              reason: '$arch: $marker',
            );
          }
          final ordinary = aot(machine: aotMachine)
            ..setAll(128, [
              0xff,
              ...utf8.encode('BLOAT_SYNC_READY BLOAT_SCALE'),
              0xfe,
            ]);
          await File('${root.path}/data/app.so').writeAsBytes(ordinary);
          // Documentation/assets may mention fixtures; only the compiled Dart
          // application image determines which entrypoint will execute.
          await File('${root.path}/data/flutter_assets/development-notes.txt')
              .writeAsString(fixtureMarkers.join('\n'));
          expect((await audit(arch))['fixture_entrypoints_absent'], isTrue);
        },
      );
    }
    test(
      'packaging a fixture entrypoint never creates a distributable',
      () async {
        final bytes = aot()..setAll(128, utf8.encode('BLOAT_SCALE_PREPARED'));
        await File('${root.path}/data/app.so').writeAsBytes(bytes);
        final parent = await Directory.systemTemp.createTemp(
          'bloat-fixture-package-',
        );
        addTearDown(() => parent.delete(recursive: true));
        final output = Directory('${parent.path}/candidate');
        await expectLater(
          createWindowsPackage(
            bundle: root,
            architecture: 'x86_64',
            lock: lock,
            repositoryRoot: repositoryRoot,
            installer: Directory('tool/windows'),
            output: output,
          ),
          throwsA(
            isA<WindowsPackageFailure>().having(
              (error) => error.message,
              'message',
              contains('fixture entry point'),
            ),
          ),
        );
        expect(await output.exists(), isFalse);
        expect(await parent.list().isEmpty, isTrue);
      },
    );
    for (final arch in ['x86_64', 'arm64']) {
      test(
        '$arch archive contains a complete verifiable installation receipt',
        () async {
          if (arch == 'arm64') {
            for (final name in [
              'bloat.exe',
              'bloat_core.dll',
              'flutter_windows.dll',
            ]) {
              await File('${root.path}/$name')
                  .writeAsBytes(image(machine: 0xaa64));
            }
            await File('${root.path}/data/app.so')
                .writeAsBytes(aot(machine: 183));
            lock['files'] = {
              'aarch64-pc-windows-msvc/bloat_core.dll': sha256
                  .convert(image(machine: 0xaa64))
                  .toString(),
            };
          }
          final parent = await Directory.systemTemp.createTemp(
            'bloat-package-output-',
          );
          addTearDown(() => parent.delete(recursive: true));
          final output = Directory('${parent.path}/candidate');
          final report = await createWindowsPackage(
            bundle: root,
            architecture: arch,
            lock: lock,
            repositoryRoot: repositoryRoot,
            installer: Directory('tool/windows'),
            output: output,
          );
          expect(report['fixture_entrypoints_absent'], isTrue);
          final bytes = await File('${output.path}/bloat-windows-$arch.zip')
              .readAsBytes();
          expect(sha256.convert(bytes).toString(), report['archive_sha256']);
          final zip = ZipDecoder().decodeBytes(bytes, verify: true);
          final receipt = zip
              .findFile('Bloat/bloat-install.json')!
              .readBytes()!;
          expect(
            sha256.convert(receipt).toString(),
            report['installation_manifest_sha256'],
          );
          final manifest = jsonDecode(utf8.decode(receipt)) as Map;
          expect(manifest['architecture'], arch);
          expect(manifest['installer'], 'bloat-windows-v1');
          final files = manifest['files'] as Map;
          expect(files, report['files']);
          expect(
            files.keys,
            containsAll(['install.ps1', 'uninstall.ps1', 'install_lib.ps1']),
          );
          expect(zip.files.length, files.length + 1);
          for (final entry in files.entries) {
            final payload = zip.findFile('Bloat/${entry.key}')!.readBytes()!;
            expect(payload.length, entry.value['size']);
            expect(sha256.convert(payload).toString(), entry.value['sha256']);
          }
        },
      );
    }
    test('packaging the same bundle twice gives the same archive', () async {
      final parent = await Directory.systemTemp.createTemp(
        'bloat-package-repeat-',
      );
      addTearDown(() => parent.delete(recursive: true));
      Future<Map<String, Object>> package(String name) => createWindowsPackage(
        bundle: root,
        architecture: 'x86_64',
        lock: lock,
        repositoryRoot: repositoryRoot,
        installer: Directory('tool/windows'),
        output: Directory('${parent.path}/$name'),
      );
      final first = await package('first');
      // ZIP stores times in two-second steps; a later run must not show.
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(await package('second'), first);
      final archives = [
        for (final name in ['first', 'second'])
          await File('${parent.path}/$name/bloat-windows-x86_64.zip')
              .readAsBytes(),
      ];
      expect(
        sha256.convert(archives[1]).toString(),
        sha256.convert(archives[0]).toString(),
      );
      for (final entry in ZipDecoder().decodeBytes(archives[0]).files) {
        expect(entry.lastModDateTime, DateTime.utc(1980), reason: entry.name);
      }
    });
    test(
      'packaging rejects installer path collisions before writing output',
      () async {
        final parent = await Directory.systemTemp.createTemp(
          'bloat-package-collision-',
        );
        addTearDown(() => parent.delete(recursive: true));
        final output = Directory('${parent.path}/candidate');
        await File('${root.path}/INSTALL.ps1').writeAsString('foreign');
        await expectLater(
          createWindowsPackage(
            bundle: root,
            architecture: 'x86_64',
            lock: lock,
            repositoryRoot: repositoryRoot,
            installer: Directory('tool/windows'),
            output: output,
          ),
          throwsA(isA<WindowsPackageFailure>()),
        );
        expect(output.existsSync(), isFalse);
      },
    );
    test(
      'rejects a PE masquerading as AOT and an AOT for the other CPU',
      () async {
        for (final bytes in [image(), aot(machine: 183)]) {
          await File('${root.path}/data/app.so').writeAsBytes(bytes);
          await expectLater(audit(), throwsA(isA<WindowsPackageFailure>()));
        }
      },
    );
    test('accepts matching ARM64 PE binaries and ELF snapshot', () async {
      for (final name in [
        'bloat.exe',
        'flutter_windows.dll',
        'bloat_core.dll',
      ]) {
        await File('${root.path}/$name').writeAsBytes(image(machine: 0xaa64));
      }
      await File('${root.path}/data/app.so').writeAsBytes(aot(machine: 183));
      lock['files'] = {
        'aarch64-pc-windows-msvc/bloat_core.dll': sha256
            .convert(image(machine: 0xaa64))
            .toString(),
      };
      expect((await audit('arm64'))['architecture'], 'arm64');
    });
    test(
      'accepts a complete consistent bundle without claiming execution',
      () async {
        await File('${root.path}/flutter_windows.dll')
            .writeAsBytes(image(dependency: 'UIAutomationCore.dll'));
        final report = await audit();
        expect(report['runtime_executed'], isFalse);
        expect(report['authenticode_verified'], isFalse);
        expect((report['files'] as Map).length, 8);
        expect(
          (report['native_license_assets'] as Map)['cargo_lock_sha256'],
          inventory['cargo_lock_sha256'],
        );
      },
    );
    test(
      'rejects missing runtime DLLs and accepts an app-local matching runtime',
      () async {
        await File('${root.path}/bloat.exe')
            .writeAsBytes(image(dependency: 'VCRUNTIME140.dll'));
        await expectLater(audit(), throwsA(isA<WindowsPackageFailure>()));
        await File('${root.path}/vcruntime140.dll').writeAsBytes(image());
        expect(await audit(), isNotEmpty);
      },
    );
    test(
      'rejects an altered native DLL even when its CPU is correct',
      () async {
        final changed = image();
        changed[1500] = 1;
        await File('${root.path}/bloat_core.dll').writeAsBytes(changed);
        await expectLater(audit(), throwsA(isA<WindowsPackageFailure>()));
      },
    );
    test(
      'rejects mixed CPUs, missing assets and development artifacts',
      () async {
        await File('${root.path}/flutter_windows.dll')
            .writeAsBytes(image(machine: 0xaa64));
        await expectLater(audit(), throwsA(isA<WindowsPackageFailure>()));
        await File('${root.path}/flutter_windows.dll').writeAsBytes(image());
        await File('${root.path}/bloat.pdb').writeAsBytes([1]);
        await expectLater(audit(), throwsA(isA<WindowsPackageFailure>()));
        await File('${root.path}/bloat.pdb').delete();
        await File('${root.path}/data/icudtl.dat').delete();
        await expectLater(audit(), throwsA(isA<WindowsPackageFailure>()));
      },
    );
    for (final name in ['notices.json', 'mpl-sources.zip']) {
      test(
        'rejects missing bundled $name despite other Flutter assets',
        () async {
          await File('${root.path}/data/flutter_assets/assets/licenses/$name')
              .delete();
          await expectLater(
            audit(),
            throwsA(
              isA<WindowsPackageFailure>().having(
                (error) => error.message,
                'message',
                contains('Bundled native license asset $name is missing'),
              ),
            ),
          );
        },
      );
      test('rejects stale bundled $name', () async {
        await File('${root.path}/data/flutter_assets/assets/licenses/$name')
            .writeAsString('stale');
        await expectLater(
          audit(),
          throwsA(
            isA<WindowsPackageFailure>().having(
              (error) => error.message,
              'message',
              contains('$name differs from the generated checkout artifact'),
            ),
          ),
        );
      });
      test('rejects missing generated $name', () async {
        await File('${repositoryRoot.path}/apps/bloat/assets/licenses/$name')
            .delete();
        await expectLater(
          audit(),
          throwsA(
            isA<WindowsPackageFailure>().having(
              (error) => error.message,
              'message',
              contains('Generated native license asset $name is missing'),
            ),
          ),
        );
      });
    }
    test(
      'rejects notices generated for another target even when bundle matches',
      () async {
        inventory['targets'] = ['aarch64-apple-darwin'];
        await publishLicenses();
        await expectLater(
          audit(),
          throwsA(
            isA<WindowsPackageFailure>().having(
              (error) => error.message,
              'message',
              contains('does not cover x86_64-pc-windows-msvc'),
            ),
          ),
        );
      },
    );
    test('rejects legacy inventory with only the Apple target', () async {
      inventory.remove('targets');
      inventory['schema'] = 1;
      inventory['target'] = 'aarch64-apple-darwin';
      await publishLicenses();
      await expectLater(
        audit(),
        throwsA(
          isA<WindowsPackageFailure>().having(
            (error) => error.message,
            'message',
            contains('needs schema 2'),
          ),
        ),
      );
    });
    test(
      'rejects generated artifacts stale for the current Cargo.lock',
      () async {
        await File(
          '${repositoryRoot.path}/packages/bloat_matrix/rust/Cargo.lock',
        ).writeAsString('New locked dependencies.\n');
        await expectLater(
          audit(),
          throwsA(
            isA<WindowsPackageFailure>().having(
              (error) => error.message,
              'message',
              contains('stale for Cargo.lock'),
            ),
          ),
        );
      },
    );
    test('rejects source ZIP inventory from another generation', () async {
      await publishLicenses(
        sourceInventory: {
          ...inventory,
          'targets': ['aarch64-apple-darwin'],
        },
      );
      await expectLater(
        audit(),
        throwsA(
          isA<WindowsPackageFailure>().having(
            (error) => error.message,
            'message',
            contains('MPL source archive does not match'),
          ),
        ),
      );
    });
    for (final changes in [
      {
        'targets': ['aarch64-apple-darwin'],
      },
      {'cargo_lock_sha256': '0' * 64},
    ]) {
      test('rejects notices with mismatched ${changes.keys.single}', () async {
        await publishLicenses(noticeChanges: changes);
        await expectLater(
          audit(),
          throwsA(
            isA<WindowsPackageFailure>().having(
              (error) => error.message,
              'message',
              contains('notices do not match the native license inventory'),
            ),
          ),
        );
      });
    }
  });
}
