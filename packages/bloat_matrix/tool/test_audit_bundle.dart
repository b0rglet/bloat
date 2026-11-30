import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import 'audit_bundle.dart';
import 'native_build.dart' show buildVerified, releaseId;

Uint8List library({
  String constant = 'expected runtime text\u0000',
  String installName = '@rpath/libbloat_core.dylib',
  int? zeroFill,
}) {
  final code = [0x1f, 0x20, 0x03, 0xd5, 0x1f, 0x20, 0x03, 0xd5];
  final text = utf8.encode(constant),
      bytes = Uint8List(
        512 + code.length + (zeroFill == null ? text.length : 0),
      );
  final data = ByteData.sublistView(bytes);
  void u32(int offset, int value) =>
      data.setUint32(offset, value, Endian.little);
  void u64(int offset, int value) =>
      data.setUint64(offset, value, Endian.little);
  void name(int offset, String value) =>
      bytes.setRange(offset, offset + value.length, ascii.encode(value));
  for (final item in [
    (0, 0xfeedfacf),
    (4, 0x100000c),
    (8, 0),
    (12, 6),
    (16, 2),
    (20, 232 + 64),
  ]) {
    u32(item.$1, item.$2);
  }
  u32(32, 0x19);
  u32(36, 232);
  name(40, '__TEXT');
  u64(56, 0x100000000);
  u64(64, 0x10000);
  u64(72, 0);
  u64(80, bytes.length);
  u32(88, 7);
  u32(92, 5);
  u32(96, 2);
  void section(
    int offset,
    String sectionName,
    int start,
    int length,
    int flags,
  ) {
    name(offset, sectionName);
    name(offset + 16, '__TEXT');
    u64(offset + 32, 0x100000000 + 512);
    u64(offset + 40, length);
    u32(offset + 48, start);
    u32(offset + 52, 2);
    u32(offset + 64, flags);
  }

  section(104, '__text', 512, code.length, 0x80000400);
  section(
    184,
    zeroFill == null ? '__cstring' : '__bss',
    zeroFill == null ? 520 : 0,
    zeroFill ?? text.length,
    zeroFill == null ? 2 : 1,
  );
  u32(264, 0xd);
  u32(268, 64);
  u32(272, 24);
  u32(280, 1);
  u32(284, 1);
  name(288, installName);
  bytes.setRange(512, 520, code);
  if (zeroFill == null) bytes.setRange(520, bytes.length, text);
  return bytes;
}

Matcher fails(String message) => throwsA(
  isA<NativeAuditFailure>().having(
    (e) => e.message,
    'message',
    contains(message),
  ),
);

void main() {
  test('framework install-name embedding preserves verified identity', () {
    final result = compareSections(
      library(installName: '@rpath/bloat_core.framework/bloat_core'),
      library(),
    );
    expect(result.$1.length, 64);
    expect(result.$2.length, 64);
  });
  test(
    'a dependency cannot replace the install identity with identical sections',
    () {
      final changed = library();
      ByteData.sublistView(changed).setUint32(264, 0xc, Endian.little);
      expect(
        () => compareSections(changed, library()),
        fails('loader metadata differs'),
      );
    },
  );
  test('loader payload bounds are checked before execution', () {
    final changed = library(), data = ByteData.sublistView(changed);
    data.setUint32(264, 0x80000033, Endian.little);
    data.setUint32(268, 16, Endian.little);
    data.setUint32(272, changed.length + 1, Endian.little);
    data.setUint32(276, 8, Endian.little);
    expect(() => loaderIdentity(changed), throwsA(isA<NativeAuditFailure>()));
  });
  test('export payload changes cannot hide behind identical sections', () {
    final source = Uint8List.fromList([
      ...library(),
      ...ascii.encode('exports!'),
    ]);
    final data = ByteData.sublistView(source);
    data.setUint32(16, 3, Endian.little);
    data.setUint32(20, 312, Endian.little);
    data.setUint32(328, 0x80000033, Endian.little);
    data.setUint32(332, 16, Endian.little);
    data.setUint32(336, source.length - 8, Endian.little);
    data.setUint32(340, 8, Endian.little);
    final changed = Uint8List.fromList(source);
    changed[changed.length - 1] ^= 1;
    expect(nativeSections(changed), nativeSections(source));
    expect(
      () => compareSections(changed, source),
      fails('loader metadata differs'),
    );
  });
  test('changed constants are rejected with unchanged instructions', () {
    final changed = library(constant: 'changed runtime text!\u0000');
    expect(
      nativeSections(changed)['__TEXT,__text'],
      nativeSections(library())['__TEXT,__text'],
    );
    expect(() => compareSections(changed, library()), fails('sections differ'));
  });
  test('zero fill is compared as a declaration, not file bytes', () {
    final source = library(zeroFill: 8192);
    expect(nativeSections(source)['__TEXT,__bss']!['bytes'], 8192);
    expect(nativeSections(source)['__TEXT,__bss']!['sha256'], isNull);
    compareSections(source, source);
    expect(
      () => compareSections(library(zeroFill: 4096), source),
      fails('sections differ'),
    );
  });
  test('out-of-file sections and duplicate sections are rejected', () {
    var changed = library();
    ByteData.sublistView(changed).setUint32(232, 0x7fffffff, Endian.little);
    expect(() => nativeSections(changed), fails('section bounds'));
    changed = library();
    changed.fillRange(184, 200, 0);
    changed.setRange(184, 190, ascii.encode('__text'));
    expect(() => nativeSections(changed), fails('duplicate section'));
  });
  test('truncated segments and unknown install names are rejected', () {
    final changed = library();
    ByteData.sublistView(changed).setUint32(36, 16, Endian.little);
    expect(
      () => nativeSections(changed),
      fails('Truncated native Mach-O segment'),
    );
    expect(
      () => loaderIdentity(library(installName: '/tmp/untrusted.dylib')),
      fails('Unexpected native install name'),
    );
  });
  test('universal headers reject empty, duplicate, overlapping and truncated entries', () {
    for (final count in [0, 17]) {
      final bytes = Uint8List(8), data = ByteData.sublistView(bytes);
      data.setUint32(0, 0xcafebabe, Endian.big);
      data.setUint32(4, count, Endian.big);
      expect(() => slices(bytes), fails('architecture count'));
    }
    final bytes = Uint8List(64), data = ByteData.sublistView(bytes);
    data.setUint32(0, 0xcafebabe, Endian.big);
    data.setUint32(4, 2, Endian.big);
    for (final offset in [8, 28]) {
      data.setUint32(offset, 0x100000c, Endian.big);
      data.setUint32(offset + 8, 48, Endian.big);
      data.setUint32(offset + 12, 8, Endian.big);
    }
    expect(() => slices(bytes), fails('Duplicate or overlapping'));
    data.setUint32(28, 0x1000007, Endian.big);
    expect(() => slices(bytes), fails('Duplicate or overlapping'));
    data.setUint32(40, 100, Endian.big);
    expect(() => slices(bytes), fails('bounds'));
    expect(
      () => slices(Uint8List.sublistView(bytes, 0, 20)),
      fails('Truncated native architecture table'),
    );
  });
  test('fat64 offsets and CPU identity preserve every slice', () {
    final image = library(),
        bytes = Uint8List(40 + image.length),
        data = ByteData.sublistView(bytes);
    data.setUint32(0, 0xcafebabf, Endian.big);
    data.setUint32(4, 1, Endian.big);
    data.setUint32(8, 0x100000c, Endian.big);
    data.setUint64(16, 40, Endian.big);
    data.setUint64(24, image.length, Endian.big);
    bytes.setRange(40, bytes.length, image);
    expect(slices(bytes).single.cpu, 0x100000c);
    expect(slices(bytes).single.bytes, image);
  });
  test('invalid candidates never reach signature tooling or dynamic loading', () async {
    final root = await Directory.systemTemp.createTemp('bloat-audit-test-');
    addTearDown(() => root.delete(recursive: true));
    final package = Directory('${root.path}/package');
    await File('${package.path}/rust/include/bloat_matrix.h')
        .create(recursive: true);
    await File('${package.path}/rust/include/bloat_matrix.h')
        .writeAsString('Desktop ABI v17');
    await File('${package.path}/dnix.lock').writeAsString('{"files":{}}');
    final binary = File(
      '${root.path}/Bloat.app/Contents/Frameworks/bloat_core.framework/Versions/A/bloat_core',
    );
    await binary.create(recursive: true);
    final data = ByteData(8)..setUint32(0, 0xcafebabe, Endian.big);
    await binary.writeAsBytes(data.buffer.asUint8List());
    var loaded = false, invoked = false;
    await expectLater(
      auditBundle(
        Directory('${root.path}/Bloat.app'),
        package: package,
        captureCommand: (_) async {
          invoked = true;
          return '';
        },
        verifyCommand: (_) async {
          invoked = true;
        },
        loadAbi: (_) {
          loaded = true;
          return 17;
        },
      ),
      fails('architecture count'),
    );
    expect(loaded, isFalse);
    expect(invoked, isFalse);
  });
  test('full hash, sections, loader and signature gates precede ABI loading', () async {
    final root = await Directory.systemTemp.createTemp('bloat-audit-test-');
    addTearDown(() => root.delete(recursive: true));
    final package = Directory('${root.path}/package');
    final source = library(),
        actual = library(installName: '@rpath/bloat_core.framework/bloat_core');
    final header = File('${package.path}/rust/include/bloat_matrix.h');
    await header.create(recursive: true);
    await header.writeAsString('Desktop ABI v17');
    await File('${package.path}/dnix.lock').writeAsString(
      jsonEncode({
        'files': {'aarch64-apple-darwin/libbloat_core.dylib': digest(source)},
      }),
    );
    final cached = File(
      '${package.path}/.dart_tool/dnix-source/aarch64-apple-darwin/key/lib/libbloat_core.dylib',
    );
    await cached.create(recursive: true);
    await cached.writeAsBytes(source);
    final binary = File(
      '${root.path}/Bloat.app/Contents/Frameworks/bloat_core.framework/Versions/A/bloat_core',
    );
    await binary.create(recursive: true);
    await binary.writeAsBytes(actual);
    final calls = <String>[];
    final result = await auditBundle(
      Directory('${root.path}/Bloat.app'),
      package: package,
      captureCommand: (_) async {
        calls.add('dependencies');
        return '\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0)';
      },
      verifyCommand: (_) async {
        calls.add('signature');
      },
      loadAbi: (_) {
        calls.add('load');
        return 17;
      },
    );
    expect(calls, ['dependencies', 'signature', 'load']);
    expect(result['abi'], 17);
    for (final mismatched in [16, 18]) {
      calls.clear();
      await expectLater(
        auditBundle(
          Directory('${root.path}/Bloat.app'),
          package: package,
          captureCommand: (_) async {
            calls.add('dependencies');
            return '\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0)';
          },
          verifyCommand: (_) async {
            calls.add('signature');
          },
          loadAbi: (_) {
            calls.add('load');
            return mismatched;
          },
        ),
        fails('ABI does not match the package schema'),
      );
      expect(calls, ['dependencies', 'signature', 'load']);
    }
    await cached.writeAsBytes([...source, 0]);
    calls.clear();
    await expectLater(
      auditBundle(
        Directory('${root.path}/Bloat.app'),
        package: package,
        loadAbi: (_) => fail('Unverified code loaded'),
      ),
      fails('No local source build'),
    );
  });
  test('the audit finds the source build that the build hook cached', () async {
    final root = await Directory.systemTemp.createTemp('bloat-audit-test-');
    addTearDown(() => root.delete(recursive: true));
    final package = Directory('${root.path}/package');
    final source = library();
    final header = File('${package.path}/rust/include/bloat_matrix.h');
    await header.create(recursive: true);
    await header.writeAsString('Desktop ABI v17');
    for (final name in ['dnix.json', 'flake.nix', 'flake.lock']) {
      await File('${package.path}/$name').writeAsString('fixture');
    }
    final files = {'aarch64-apple-darwin/libbloat_core.dylib': digest(source)};
    await File(
      '${package.path}/dnix.lock',
    ).writeAsString(jsonEncode({'release': releaseId(files), 'files': files}));
    final built = File('${root.path}/source build/libbloat_core.dylib');
    await built.create(recursive: true);
    await built.writeAsBytes(source);
    // The hook's own cache fill, so the audit follows wherever it keeps it.
    await buildVerified(
      package,
      'aarch64-apple-darwin',
      Directory('${root.path}/hook output'),
      sourceBuilder: (
        root,
        target,
        output, {
        bool rebuild = false,
        Object? wslDistributionName,
      }) async => built,
    );
    final binary = File(
      '${root.path}/Bloat.app/Contents/Frameworks/bloat_core.framework/Versions/A/bloat_core',
    );
    await binary.create(recursive: true);
    await binary.writeAsBytes(
      library(installName: '@rpath/bloat_core.framework/bloat_core'),
    );
    final result = await auditBundle(
      Directory('${root.path}/Bloat.app'),
      package: package,
      captureCommand: (_) async =>
          '\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0)',
      verifyCommand: (_) async {},
      loadAbi: (_) => 17,
    );
    expect(result['abi'], 17);
  });
}
