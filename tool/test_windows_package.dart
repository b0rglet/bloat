import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import 'lib/native_license_sources.dart';
import 'lib/fixture_entrypoints.dart';
import 'lib/nsis.dart';
import 'package_windows.dart';

Uint8List image({
  int machine = 0x8664,
  String? dependency,
  List<int>? version,
}) {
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
  if (version != null) {
    // RT_VERSION -> name 1 -> language 0x409 -> VS_VERSIONINFO.
    const file = 1200, rva = 4096 + file - 512;
    dword(280, rva);
    dword(284, 180);
    void directory(int at, int id, int target) {
      word(file + at + 14, 1);
      dword(file + at + 16, id);
      dword(file + at + 20, target);
    }

    directory(0, 16, 0x80000000 | 24);
    directory(24, 1, 0x80000000 | 48);
    directory(48, 0x409, 72);
    dword(file + 72, rva + 88);
    dword(file + 76, 92);
    word(file + 88, 92);
    word(file + 90, 52);
    for (final (index, unit) in 'VS_VERSION_INFO'.codeUnits.indexed) {
      word(file + 94 + index * 2, unit);
    }
    dword(file + 128, 0xfeef04bd);
    dword(file + 144, version[0] << 16 | version[1]);
    dword(file + 148, version[2] << 16 | version[3]);
  }
  bytes.setAll(0, data.buffer.asUint8List());
  if (dependency != null) bytes.setAll(568, dependency.codeUnits);
  return bytes;
}

/// A 32-bit x86 PE header, which is what NSIS emits, with a distinct tag.
Uint8List nsisImage(String tag) {
  final bytes = Uint8List(512), data = ByteData.sublistView(bytes);
  data.setUint16(0, 0x5a4d, Endian.little);
  data.setUint32(0x3c, 0x80, Endian.little);
  data.setUint32(0x80, 0x4550, Endian.little);
  data.setUint16(0x84, 0x014c, Endian.little);
  bytes.setAll(0x100, utf8.encode(tag));
  return bytes;
}

/// Simulates only the makensis process. Staged inputs and payload.nsh are the
/// real files the packager wrote; extraction is decoded from payload.nsh.
class FakeNsisCompiler implements WindowsInstallerCompiler {
  final stages = <Map<String, String>>[];
  final extracted = <String, Uint8List>{};
  String? fail;
  String version = 'v3.12';

  @override
  Future<Map<String, Object>> compile(
    Directory stage,
    Map<String, String> defines,
  ) async {
    stages.add(defines);
    expect(File('${stage.path}/bloat.nsi').existsSync(), isTrue);
    expect(File('${stage.path}/app_icon.ico').existsSync(), isTrue);
    final script = await File('${stage.path}/payload.nsh').readAsString();
    if (defines['BLOAT_STAGE'] == fail) {
      throw const NsisFailure('Synthetic NSIS failure.');
    }
    if (defines['BLOAT_STAGE'] == 'uninstaller') {
      expect(script, isEmpty);
      await File('${stage.path}/uninstall.exe')
          .writeAsBytes(nsisImage('uninstaller'));
    } else {
      const prefix = r'$PLUGINSDIR\candidate\Bloat\';
      final file = RegExp(r'^File "/oname=([^"]+)" "payload/(\d+)"$');
      for (final line in script.split('\n')) {
        final match = file.firstMatch(line);
        if (match == null) continue;
        expect(match.group(1), startsWith(prefix));
        final name = match
            .group(1)!
            .substring(prefix.length)
            .replaceAll(r'\', '/')
            .replaceAll(r'$$', r'$');
        extracted[name] = await File('${stage.path}/payload/${match.group(2)}')
            .readAsBytes();
      }
      await File('${stage.path}/installer-stage.exe')
          .writeAsBytes(nsisImage('setup'));
    }
    return {'version': version, 'nixpkgs': 'synthetic'};
  }
}

class _ChangingCompiler extends FakeNsisCompiler {
  @override
  Future<Map<String, Object>> compile(
    Directory stage,
    Map<String, String> defines,
  ) async {
    final identity = await super.compile(stage, defines);
    version = 'v3.13';
    return identity;
  }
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
  group('NSIS packaging inputs', () {
    test('app versions map to Windows four-part versions', () {
      expect(windowsFileVersion('0.1.0+1'), '0.1.0.1');
      expect(windowsFileVersion('12.0.65535'), '12.0.65535.0');
      for (final invalid in ['1.0', '1.0.0-beta+1', '1.0.0+65536', 'v1.0.0']) {
        expect(
          () => windowsFileVersion(invalid),
          throwsA(isA<WindowsPackageFailure>()),
          reason: invalid,
        );
      }
    });
    test('version resources are read from bounded PE resources', () {
      expect(windowsImageVersion(image(version: [1, 2, 3, 4])), '1.2.3.4');
      expect(
        windowsImageVersion(image(machine: 0xaa64, version: [0, 1, 0, 1])),
        '0.1.0.1',
      );
      final damaged = image(version: [1, 2, 3, 4])..[1200 + 128] ^= 1;
      for (final bytes in [image(), damaged, Uint8List(64)]) {
        expect(
          () => windowsImageVersion(bytes),
          throwsA(isA<WindowsPackageFailure>()),
        );
      }
    });
    test('payload commands escape names and extract beneath the candidate', () {
      expect(
        nsisPayload([
          'bloat.exe',
          r'data/flutter_assets/$HOME é.txt',
          'data/icudtl.dat',
        ]),
        '; Generated by tool/package_windows.dart from audited candidate bytes.\n'
        r'SetOutPath "$PLUGINSDIR\candidate\Bloat"'
        '\n'
        r'File "/oname=$PLUGINSDIR\candidate\Bloat\bloat.exe" "payload/0"'
        '\n'
        r'SetOutPath "$PLUGINSDIR\candidate\Bloat\data\flutter_assets"'
        '\n'
        r'File "/oname=$PLUGINSDIR\candidate\Bloat\data\flutter_assets\$$HOME é.txt" "payload/1"'
        '\n'
        r'SetOutPath "$PLUGINSDIR\candidate\Bloat\data"'
        '\n'
        r'File "/oname=$PLUGINSDIR\candidate\Bloat\data\icudtl.dat" "payload/2"'
        '\n',
      );
      for (final name in ['../escape', 'data/"quoted"', r'data\name']) {
        expect(
          () => nsisPayload([name]),
          throwsA(isA<WindowsPackageFailure>()),
        );
      }
    });
    test('nixpkgs is pinned through the dnix lock, including follows', () {
      final lock = jsonDecode(
        File('packages/bloat_matrix/flake.lock').readAsStringSync(),
      ) as Map<String, dynamic>;
      expect(
        pinnedNixpkgs(lock),
        matches(
          RegExp(
            r'^github:NixOS/nixpkgs/[0-9a-f]{40}\?narHash=sha256-[^&]+%3D$',
          ),
        ),
      );
      const locked = {
        'type': 'github',
        'owner': 'NixOS',
        'repo': 'nixpkgs',
        'rev': '0123456789abcdef0123456789abcdef01234567',
        'narHash': 'sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA+=',
      };
      Map<String, dynamic> fixture(Object nixpkgs, Map<String, Object> node) =>
          {
            'root': 'root',
            'nodes': {
              'root': {
                'inputs': {'dnix': 'dnix', 'nixpkgs': 'pkgs'},
              },
              'dnix': {
                'inputs': {'nixpkgs': nixpkgs},
              },
              'pkgs': {'locked': node},
            },
          };
      expect(
        pinnedNixpkgs(fixture(['nixpkgs'], locked)),
        'github:NixOS/nixpkgs/${locked['rev']}?narHash=sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA%2B%3D',
      );
      for (final broken in [
        fixture('missing', locked),
        fixture('pkgs', {...locked, 'owner': 'someone'}),
        fixture('pkgs', {...locked, 'rev': 'main'}),
        fixture('pkgs', {...locked, 'narHash': 'sha256-short'}),
        <String, dynamic>{},
      ]) {
        expect(() => pinnedNixpkgs(broken), throwsA(isA<NsisFailure>()));
      }
    });
    test('the pinned compiler passes paths and settings as arguments', () async {
      final calls = <List<String>>[];
      var output =
          'bloat-nsis v3.12 /nix/store/7xpb3ds289x7lld4p8qsxl33x8rj3a6j-nsis-3.12\n';
      var exit = 0;
      PinnedNsisCompiler compiler({
        required bool windows,
        String? distribution,
      }) => PinnedNsisCompiler(
        nixpkgs: 'github:NixOS/nixpkgs/rev?narHash=x',
        wslDistribution: distribution,
        windows: windows,
        run: (executable, arguments) async {
          calls.add([executable, ...arguments]);
          return (exitCode: exit, stdout: output);
        },
      );
      final stage = Directory(r'C:\Temp\bloat nsis $stage');
      final defines = {'BLOAT_STAGE': 'installer', 'BLOAT_VERSION': '0.1.0+1'};
      final identity = await compiler(
        windows: true,
        distribution: 'Fixture Linux',
      ).compile(stage, defines);
      expect(identity, {
        'version': 'v3.12',
        'store_path': '/nix/store/7xpb3ds289x7lld4p8qsxl33x8rj3a6j-nsis-3.12',
        'nixpkgs': 'github:NixOS/nixpkgs/rev?narHash=x',
      });
      expect(calls.single.sublist(0, 9), [
        'wsl.exe',
        '--distribution',
        'Fixture Linux',
        '--cd',
        '/',
        '--exec',
        '/bin/sh',
        '-c',
        nsisScript,
      ]);
      expect(calls.single.sublist(9), [
        'bloat-nsis',
        'wsl',
        'github:NixOS/nixpkgs/rev?narHash=x',
        stage.absolute.path,
        '-DBLOAT_STAGE=installer',
        '-DBLOAT_VERSION=0.1.0+1',
      ]);
      calls.clear();
      await compiler(windows: false).compile(stage, defines);
      expect(calls.single.sublist(0, 5), [
        '/bin/sh',
        '-c',
        nsisScript,
        'bloat-nsis',
        'native',
      ]);
      for (final invalid in [
        {'BLOAT_VERSION': '1.0" -XOutFile evil'},
        {'OUTFILE': 'x'},
      ]) {
        await expectLater(
          compiler(windows: false).compile(stage, invalid),
          throwsA(isA<NsisFailure>()),
        );
      }
      exit = 1;
      await expectLater(
        compiler(windows: false).compile(stage, defines),
        throwsA(isA<NsisFailure>()),
      );
      exit = 0;
      output = 'no identity\n';
      await expectLater(
        compiler(windows: false).compile(stage, defines),
        throwsA(isA<NsisFailure>()),
      );
      expect(
        () => compiler(windows: true, distribution: ' '),
        throwsA(isA<NsisFailure>()),
      );
    });
  });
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
    late FakeNsisCompiler compiler;
    Future<Map<String, Object>> package(
      Directory output, {
      String architecture = 'x86_64',
      String version = '0.1.0+1',
    }) => createWindowsPackage(
      bundle: root,
      architecture: architecture,
      version: version,
      lock: lock,
      repositoryRoot: repositoryRoot,
      installer: Directory('tool/windows'),
      compiler: compiler,
      output: output,
    );
    Future<Directory> outputParent() async {
      final parent = await Directory.systemTemp.createTemp(
        'bloat-package-output-',
      );
      addTearDown(() => parent.delete(recursive: true));
      return parent;
    }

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
        await file.writeAsBytes(
          image(version: name == 'bloat.exe' ? [0, 1, 0, 1] : null),
        );
      }
      final icon = File(
        '${repositoryRoot.path}/apps/bloat/windows/runner/resources/app_icon.ico',
      );
      await icon.parent.create(recursive: true);
      await icon.writeAsBytes([0, 0, 1, 0]);
      compiler = FakeNsisCompiler();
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
          package(output),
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
        expect(compiler.stages, isEmpty);
      },
    );
    test(
      'an AOT snapshot that records the checkout path is rejected',
      () async {
        const registrant =
            '.dart_tool/flutter_build/dart_plugin_registrant.dart';
        // The strings as the snapshot keeps them: NUL-terminated, among others.
        Uint8List withStrings(List<String> strings) => aot()
          ..setAll(128, [
            for (final value in strings) ...[...latin1.encode(value), 0],
          ]);
        final leaked =
            'file:///C:/Users/someone/projects/bloat/apps/bloat/$registrant';
        final throughDrive = 'file:///Z:/apps/bloat/$registrant';
        expect(windowsAotCheckoutPaths(withStrings(['file:///', leaked])), [
          leaked,
        ]);
        expect(
          windowsAotCheckoutPaths(withStrings(['file:///', throughDrive])),
          isEmpty,
        );
        expect(
          windowsAotCheckoutPaths(
            withStrings(['file:///z:/apps/bloat/$registrant']),
          ),
          isEmpty,
        );
        expect(
          windowsAotCheckoutPaths(
            withStrings(['file:///D:/src/other/apps/bloat/$registrant']),
          ),
          ['file:///D:/src/other/apps/bloat/$registrant'],
        );

        await File('${root.path}/data/app.so')
            .writeAsBytes(withStrings(['file:///', leaked]));
        await expectLater(
          audit('x86_64'),
          throwsA(
            isA<WindowsPackageFailure>().having(
              (error) => error.message,
              'message',
              allOf(contains('records the build path'), contains(leaked)),
            ),
          ),
        );
        await File('${root.path}/data/app.so')
            .writeAsBytes(withStrings(['file:///', throughDrive]));
        expect((await audit('x86_64'))['architecture'], 'x86_64');
      },
    );
    for (final arch in ['x86_64', 'arm64']) {
      test(
        '$arch ZIP and NSIS setup share a complete verifiable receipt',
        () async {
          if (arch == 'arm64') {
            for (final name in [
              'bloat.exe',
              'bloat_core.dll',
              'flutter_windows.dll',
            ]) {
              await File('${root.path}/$name').writeAsBytes(
                image(
                  machine: 0xaa64,
                  version: name == 'bloat.exe' ? [0, 1, 0, 1] : null,
                ),
              );
            }
            await File('${root.path}/data/app.so')
                .writeAsBytes(aot(machine: 183));
            lock['files'] = {
              'aarch64-pc-windows-msvc/bloat_core.dll': sha256
                  .convert(image(machine: 0xaa64))
                  .toString(),
            };
          }
          // Asset names reach NSIS as strings, where `$` must be escaped.
          await File('${root.path}/data/flutter_assets/price \$5.txt')
              .writeAsString('escaped');
          final output = Directory('${(await outputParent()).path}/candidate');
          final report = await package(output, architecture: arch);
          expect(report['fixture_entrypoints_absent'], isTrue);
          expect(report['version'], '0.1.0+1');
          expect(compiler.stages, [
            for (final stage in ['uninstaller', 'installer'])
              {
                'BLOAT_ARCH': arch,
                'BLOAT_VERSION': '0.1.0+1',
                'BLOAT_FILE_VERSION': '0.1.0.1',
                'BLOAT_STAGE': stage,
              },
          ]);
          final setup = await File(
            '${output.path}/bloat-windows-$arch-setup.exe',
          ).readAsBytes();
          expect(setup, nsisImage('setup'));
          final installer = report['installer'] as Map;
          expect(installer['file'], 'bloat-windows-$arch-setup.exe');
          expect(installer['sha256'], sha256.convert(setup).toString());
          expect(installer['size'], setup.length);
          expect(installer['nsis'], {
            'version': 'v3.12',
            'nixpkgs': 'synthetic',
          });
          expect(
            installer['script_sha256'],
            sha256
                .convert(await File('tool/windows/bloat.nsi').readAsBytes())
                .toString(),
          );
          expect(
            jsonDecode(
              await File('${output.path}/manifest.json').readAsString(),
            ),
            jsonDecode(jsonEncode(report)),
          );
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
          for (final entry in zip.files) {
            expect(entry.lastModDateTime.year, 1980);
          }
          final manifest = jsonDecode(utf8.decode(receipt)) as Map;
          expect(manifest['architecture'], arch);
          expect(manifest['installer'], 'bloat-windows-v1');
          final files = manifest['files'] as Map;
          expect(files, report['files']);
          expect(
            files.keys,
            containsAll([
              'install.ps1',
              'uninstall.ps1',
              'install_lib.ps1',
              'uninstall.exe',
              r'data/flutter_assets/price $5.txt',
            ]),
          );
          expect(
            files['uninstall.exe']['sha256'],
            sha256.convert(nsisImage('uninstaller')).toString(),
          );
          expect(zip.files.length, files.length + 1);
          // The setup extracts exactly the ZIP's payload and receipt.
          expect(compiler.extracted.keys.toSet(), {
            ...files.keys,
            'bloat-install.json',
          });
          expect(compiler.extracted['bloat-install.json'], receipt);
          for (final entry in files.entries) {
            final payload = zip.findFile('Bloat/${entry.key}')!.readBytes()!;
            expect(payload.length, entry.value['size']);
            expect(sha256.convert(payload).toString(), entry.value['sha256']);
            expect(compiler.extracted[entry.key], payload);
          }
        },
      );
    }
    test('packaging the same bundle twice gives the same archive', () async {
      final parent = await outputParent();
      final first = await package(Directory('${parent.path}/first'));
      // ZIP stores times in two-second steps; a later run must not show.
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(await package(Directory('${parent.path}/second')), first);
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
    test('NSIS failure leaves no candidate output', () async {
      for (final stage in ['uninstaller', 'installer']) {
        compiler = FakeNsisCompiler()..fail = stage;
        final output = Directory('${(await outputParent()).path}/candidate');
        await expectLater(
          package(output),
          throwsA(
            isA<WindowsPackageFailure>().having(
              (error) => error.message,
              'message',
              'Synthetic NSIS failure.',
            ),
          ),
        );
        expect(output.existsSync(), isFalse);
      }
    });
    test('an NSIS release other than the pinned one is rejected', () async {
      compiler = FakeNsisCompiler()..version = 'v3.13';
      final output = Directory('${(await outputParent()).path}/candidate');
      await expectLater(
        package(output),
        throwsA(
          isA<WindowsPackageFailure>().having(
            (error) => error.message,
            'message',
            contains('not the pinned $pinnedNsisVersion'),
          ),
        ),
      );
      expect(output.existsSync(), isFalse);
    });
    test('the receipt lists files in sorted order', () async {
      final output = Directory('${(await outputParent()).path}/candidate');
      await package(output);
      final zip = ZipDecoder().decodeBytes(
        File('${output.path}/bloat-windows-x86_64.zip').readAsBytesSync(),
      );
      final receipt = jsonDecode(
        utf8.decode(
          zip.files
                  .singleWhere((f) => f.name == 'Bloat/bloat-install.json')
                  .content
              as List<int>,
        ),
      ) as Map;
      final names = (receipt['files'] as Map).keys.cast<String>().toList();
      expect(names, [...names]..sort());
    });
    test('a compiler change between NSIS stages is rejected', () async {
      compiler = _ChangingCompiler();
      final output = Directory('${(await outputParent()).path}/candidate');
      await expectLater(package(output), throwsA(isA<WindowsPackageFailure>()));
      expect(output.existsSync(), isFalse);
    });
    test('bloat.exe must carry the pubspec version', () async {
      final output = Directory('${(await outputParent()).path}/candidate');
      await expectLater(
        package(output, version: '0.1.0+2'),
        throwsA(
          isA<WindowsPackageFailure>().having(
            (error) => error.message,
            'message',
            contains('bloat.exe has version 0.1.0.1'),
          ),
        ),
      );
      await File('${root.path}/bloat.exe').writeAsBytes(image());
      await expectLater(
        package(output),
        throwsA(
          isA<WindowsPackageFailure>().having(
            (error) => error.message,
            'message',
            contains('no valid version resource'),
          ),
        ),
      );
      expect(output.existsSync(), isFalse);
      expect(compiler.stages, isEmpty);
    });
    for (final name in ['INSTALL.ps1', 'Uninstall.exe']) {
      test(
        'packaging rejects installer path collision $name before writing output',
        () async {
          final output = Directory('${(await outputParent()).path}/candidate');
          await File('${root.path}/$name').writeAsBytes(
            name.endsWith('.exe') ? image() : utf8.encode('foreign'),
          );
          await expectLater(
            package(output),
            throwsA(
              isA<WindowsPackageFailure>().having(
                (error) => error.message,
                'message',
                contains('reserved installer path'),
              ),
            ),
          );
          expect(output.existsSync(), isFalse);
          expect(compiler.stages, isEmpty);
        },
      );
    }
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
