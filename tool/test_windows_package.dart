import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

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

void main() {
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
    late Map<String, dynamic> lock;
    setUp(() async {
      root = await Directory.systemTemp.createTemp(
        'bloat-windows-package-test-',
      );
      for (final name in [
        'bloat.exe',
        'flutter_windows.dll',
        'bloat_core.dll',
        'data/app.so',
      ]) {
        final file = File('${root.path}/$name');
        await file.parent.create(recursive: true);
        await file.writeAsBytes(image());
      }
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
    });
    tearDown(() async => root.delete(recursive: true));
    test(
      'accepts a complete consistent bundle without claiming execution',
      () async {
        final report = await auditWindowsBundle(root, 'x86_64', lock);
        expect(report['runtime_executed'], isFalse);
        expect(report['authenticode_verified'], isFalse);
        expect((report['files'] as Map).length, 6);
      },
    );
    test(
      'rejects missing runtime DLLs and accepts an app-local matching runtime',
      () async {
        await File('${root.path}/bloat.exe')
            .writeAsBytes(image(dependency: 'VCRUNTIME140.dll'));
        await expectLater(
          auditWindowsBundle(root, 'x86_64', lock),
          throwsA(isA<WindowsPackageFailure>()),
        );
        await File('${root.path}/vcruntime140.dll').writeAsBytes(image());
        expect(await auditWindowsBundle(root, 'x86_64', lock), isNotEmpty);
      },
    );
    test(
      'rejects an altered native DLL even when its CPU is correct',
      () async {
        final changed = image();
        changed[1500] = 1;
        await File('${root.path}/bloat_core.dll').writeAsBytes(changed);
        await expectLater(
          auditWindowsBundle(root, 'x86_64', lock),
          throwsA(isA<WindowsPackageFailure>()),
        );
      },
    );
    test(
      'rejects mixed CPUs, missing assets and development artifacts',
      () async {
        await File('${root.path}/flutter_windows.dll')
            .writeAsBytes(image(machine: 0xaa64));
        await expectLater(
          auditWindowsBundle(root, 'x86_64', lock),
          throwsA(isA<WindowsPackageFailure>()),
        );
        await File('${root.path}/flutter_windows.dll').writeAsBytes(image());
        await File('${root.path}/bloat.pdb').writeAsBytes([1]);
        await expectLater(
          auditWindowsBundle(root, 'x86_64', lock),
          throwsA(isA<WindowsPackageFailure>()),
        );
        await File('${root.path}/bloat.pdb').delete();
        await File('${root.path}/data/icudtl.dat').delete();
        await expectLater(
          auditWindowsBundle(root, 'x86_64', lock),
          throwsA(isA<WindowsPackageFailure>()),
        );
      },
    );
  });
}
