import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import 'lib/build_tools.dart';
import 'lib/tool_runtime.dart';
import 'sdk_patches.dart';

List<int> crate(List<ArchiveFile> entries) {
  final archive = Archive();
  for (final entry in entries) {
    archive.add(entry);
  }
  return GZipEncoder().encode(TarEncoder().encode(archive));
}

String checksum(List<int> bytes) => sha256.convert(bytes).toString();
ArchiveFile file(String name, String value) =>
    ArchiveFile(name, utf8.encode(value).length, utf8.encode(value));

void main() {
  late Directory root, destination;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bloat-sdk-test-');
    destination = await Directory('${root.path}/extracted').create();
  });
  tearDown(() => root.delete(recursive: true));
  test('Cargo cache follows the platform profile and explicit override', () {
    final profile = root.path;
    final expected = Directory('${root.path}/.cargo').absolute.uri;
    Directory? resolve(Map<String, String> env, {bool windows = true}) =>
        defaultCargoHome(environment: env, windows: windows);
    expect(resolve({'USERPROFILE': profile})?.absolute.uri, expected);
    expect(resolve({'HOME': profile}, windows: false)?.absolute.uri, expected);
    expect(resolve({'HOME': profile}), isNull);
    expect(
      resolve({'USERPROFILE': profile, 'CARGO_HOME': 'custom'})?.path,
      'custom',
    );
  });
  test('only a full hash verified archive is extracted', () async {
    final bytes = crate([file('fixture-1.0/src/lib.rs', 'upstream\n')]);
    expect(
      () => extractVerifiedSdkArchive(
        bytes,
        'fixture',
        '1.0',
        'wrong',
        destination,
      ),
      throwsA(isA<ToolFailure>()),
    );
    expect(await destination.list().toList(), isEmpty);
    extractVerifiedSdkArchive(
      bytes,
      'fixture',
      '1.0',
      checksum(bytes),
      destination,
    );
    expect(
      await File('${destination.path}/src/lib.rs').readAsString(),
      'upstream\n',
    );
  });
  test('unsafe prefixes, traversal and symbolic links are rejected before any extraction', () async {
    for (final entry in [
      file('other-1.0/file', 'unrelated'),
      file('fixture-1.0/../escape', 'escape'),
      ArchiveFile.symlink('fixture-1.0/link', '../outside'),
    ]) {
      final bytes = crate([file('fixture-1.0/safe', 'safe'), entry]);
      expect(
        () => extractVerifiedSdkArchive(
          bytes,
          'fixture',
          '1.0',
          checksum(bytes),
          destination,
        ),
        throwsA(isA<ToolFailure>()),
      );
      expect(await destination.list().toList(), isEmpty);
    }
  });
  test('hard links are rejected before any extraction', () async {
    final archive = Archive()
      ..add(ArchiveFile.symlink('fixture-1.0/link', 'fixture-1.0/source'));
    final tar = TarEncoder().encode(archive);
    tar[156] = 0x31; // POSIX hard-link entry, instead of a symbolic link.
    tar.fillRange(148, 156, 0x20);
    final sum = tar.take(512).fold<int>(0, (total, byte) => total + byte);
    tar.setRange(
      148,
      156,
      ascii.encode('${sum.toRadixString(8).padLeft(6, '0')}\u0000 '),
    );
    final bytes = GZipEncoder().encode(tar);
    expect(
      () => extractVerifiedSdkArchive(
        bytes,
        'fixture',
        '1.0',
        checksum(bytes),
        destination,
      ),
      throwsA(isA<ToolFailure>()),
    );
    expect(await destination.list().toList(), isEmpty);
  });
  test(
    'offline archives require a verified cache and never silently fallback',
    () async {
      final local = File('${root.path}/.tools/sdk-upstream/fixture-1.0.crate');
      await local.create(recursive: true);
      await local.writeAsString('corrupt');
      await expectLater(
        sdkArchive(
          'fixture',
          '1.0',
          'unavailable',
          destination,
          root: root,
          cargoHome: Directory('${root.path}/empty-cargo'),
          offline: true,
        ),
        throwsA(
          isA<ToolFailure>().having(
            (e) => e.message,
            'message',
            contains('verified local'),
          ),
        ),
      );
      expect(await destination.list().toList(), isEmpty);
    },
  );
  test('source fingerprints ignore build caches and reject symlinks', () async {
    final source = File('${destination.path}/src/lib.rs');
    await source.create(recursive: true);
    await source.writeAsString('source');
    final cache = File('${destination.path}/target/build/cache');
    await cache.create(recursive: true);
    await cache.writeAsString('ignored');
    expect((await sdkFiles(destination)).keys, ['src/lib.rs']);
    // Only the crate's own target is a build cache; a nested one is source
    // the native build would compile without this audit.
    final nested = File('${destination.path}/src/target/foo.rs')
      ..createSync(recursive: true);
    await expectLater(sdkFiles(destination), throwsA(isA<ToolFailure>()));
    nested.parent.deleteSync(recursive: true);
    expect((await sdkFiles(destination)).keys, ['src/lib.rs']);
    await Link('${destination.path}/untrusted').create(source.path);
    await expectLater(sdkFiles(destination), throwsA(isA<ToolFailure>()));
  });
  test('generation plus offline patch reconstructs exact vendor and detects later drift', () async {
    final bytes = crate([
      file('fixture-1.0/src/lib.rs', 'const FIX: bool = false;\n'),
    ]);
    final local = File('${root.path}/.tools/sdk-upstream/fixture-1.0.crate');
    await local.create(recursive: true);
    await local.writeAsBytes(bytes);
    final vendor = File(
      '${root.path}/packages/bloat_matrix/rust/vendor/fixture/src/lib.rs',
    );
    await vendor.create(recursive: true);
    await vendor.writeAsString('// Crédit\nconst FIX: bool = true;\n');
    final packages = {'fixture': ('1.0', checksum(bytes))},
        tools = BuildTools(root: root),
        cargo = Directory('${root.path}/empty-cargo');
    await checkSdkPatches(
      generate: true,
      offline: true,
      tools: tools,
      packages: packages,
      cargoHome: cargo,
    );
    final patch = File(
      '${root.path}/packages/bloat_matrix/rust/patches/fixture.patch',
    );
    final text = await patch.readAsString();
    expect(text, contains('--- a/src/lib.rs\n'));
    expect(text, contains('+// Crédit\n'));
    expect(text, isNot(contains('\t')));
    await checkSdkPatches(
      offline: true,
      tools: tools,
      packages: packages,
      cargoHome: cargo,
    );
    await vendor.writeAsString(
      'const FIX: bool = true;\nconst DRIFT: bool = true;\n',
    );
    await expectLater(
      checkSdkPatches(
        offline: true,
        tools: tools,
        packages: packages,
        cargoHome: cargo,
      ),
      throwsA(
        isA<ToolFailure>().having(
          (e) => e.message,
          'message',
          contains('vendor differs'),
        ),
      ),
    );
  });
}
