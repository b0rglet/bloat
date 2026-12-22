import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import 'lib/build_tools.dart';
import 'lib/fixture_entrypoints.dart';
import 'lib/native_license_sources.dart';
import 'lib/native_windows.dart';
import 'lib/plist.dart';
import 'lib/tool_runtime.dart';
import 'package_alpha.dart';

const localSigning =
    'CodeDirectory flags=0x10002(adhoc,runtime)\nSignature=adhoc';
const distributionSigning =
    'CodeDirectory flags=0x10000(runtime)\nAuthority=Developer ID Application';
const localException = {
  'com.apple.security.app-sandbox': true,
  'com.apple.security.cs.disable-library-validation': true,
};

class SigningTools extends BuildTools {
  SigningTools(Directory directory) : super(root: directory);
  @override
  Future<ProcessResult> run(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
    bool quiet = false,
  }) async => ProcessResult(0, 0, '', '');
  @override
  Future<ProcessResult> result(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
  }) async => command.contains('--verbose=4')
      ? ProcessResult(0, 0, '', localSigning)
      : ProcessResult(0, 0, encodePlist(localException), '');
}

class PackagingTools extends BuildTools {
  PackagingTools({required super.root});
  final events = <String>[];
  String processList = '';
  bool failImageVerification = false;
  Future<void> assertLocked() async => expectLater(
    withDesktopBuildLock(() async {}, root: root),
    throwsA(isA<ToolFailure>()),
  );
  Future<void> copy(Directory source, Directory target) async {
    await target.create(recursive: true);
    await for (final entity in source.list(followLinks: false)) {
      final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (entity is File) {
        await entity.copy('${target.path}/$name');
      } else if (entity is Directory) {
        await copy(entity, Directory('${target.path}/$name'));
      }
    }
  }

  @override
  Future<void> logged(
    List<String> command,
    File log, {
    Directory? cwd,
    Map<String, String>? environment,
    bool tee = false,
  }) async {
    await assertLocked();
    expect(environment?[nativeWindowsBuildSetting], 'YES');
    events.add('build');
    final app = Directory(
      '${root.path}/apps/bloat/build/macos/Build/Products/Release/Bloat.app',
    );
    await app.create(recursive: true);
    await File('${app.path}/normal-app').writeAsString('mock application');
  }

  @override
  Future<ProcessResult> run(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
    bool quiet = false,
  }) async {
    await assertLocked();
    if (command.first == 'bash') {
      events.add('finalize');
    } else if (command.first == '/bin/chmod') {
      expect(command.sublist(1, 3), ['-R', 'a+rX']);
      final result = await Process.run(command.first, command.skip(1).toList());
      expect(result.exitCode, 0);
    } else if (command.first == '/usr/bin/hdiutil') {
      events.add(command[1]);
      if (command[1] == 'create') {
        final payload = Directory(command[command.indexOf('-srcfolder') + 1]);
        expect(
          await payload.list(followLinks: false).map((e) => e.path).toList(),
          unorderedEquals([
            '${payload.path}/Bloat.app',
            '${payload.path}/Applications',
          ]),
        );
        expect(
          await Link('${payload.path}/Applications').target(),
          '/Applications',
        );
        await File(command.last).writeAsString('mock disk image');
      } else {
        expect(command[1], 'verify');
        expect(await File(command.last).readAsString(), 'mock disk image');
        if (failImageVerification) {
          throw const ToolFailure('Damaged disk image');
        }
      }
    } else if (command[1] == '-c') {
      events.add('archive');
      await File(command.last).writeAsString('mock archive');
    } else {
      events.add('copy');
      await copy(Directory(command[1]), Directory(command[2]));
    }
    return ProcessResult(0, 0, '', '');
  }

  @override
  Future<String> output(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
  }) async {
    await assertLocked();
    return processList;
  }
}

class TestPackager extends AlphaPackager {
  TestPackager(PackagingTools context) : super(tools: context);
  @override
  Future<Map<String, dynamic>> audit(Directory app) async {
    final context = tools as PackagingTools;
    await context.assertLocked();
    context.events.add('audit');
    expect(await File('${app.path}/normal-app').exists(), isTrue);
    return {'native_abi': 17};
  }
}

// Binary plist conversion uses the host's /usr/bin/plutil.
const _macosHostOnly = 'Converts binary plists with /usr/bin/plutil.';

void main() {
  const macosBuildLock = {
    'windows': Skip(
      "Requires the macOS packaging workflow's POSIX build lock.",
    ),
  };

  test(
    'local exception is accurately recorded and distribution cannot retain it',
    () {
      final policy = releaseSigningPolicy(localSigning, localException);
      expect(policy['hardened_runtime_verified'], isTrue);
      expect(policy['library_validation_enabled'], isFalse);
      expect(policy['local_adhoc_library_validation_exception'], isTrue);
      expect(
        () => releaseSigningPolicy(distributionSigning, localException),
        throwsA(isA<ToolFailure>()),
      );
      expect(
        releaseSigningPolicy(distributionSigning, {
          'com.apple.security.app-sandbox': true,
        })['library_validation_enabled'],
        isTrue,
      );
    },
  );
  test('the macOS release permits the two declared call devices', () async {
    final runner = '${repoRoot.path}/apps/bloat/macos/Runner';
    final entitlements = await readPlist(File('$runner/Release.entitlements'));
    final info = await readPlist(File('$runner/Info.plist'));
    expect(entitlements['com.apple.security.device.audio-input'], isTrue);
    expect(entitlements['com.apple.security.device.camera'], isTrue);
    expect(info['NSMicrophoneUsageDescription'], isNotEmpty);
    expect(info['NSCameraUsageDescription'], isNotEmpty);
    releaseSigningPolicy(localSigning, entitlements);
    expect(
      () => releaseSigningPolicy(localSigning, {
        ...entitlements,
        'com.apple.security.device.usb': true,
      }),
      throwsA(isA<ToolFailure>()),
    );
  });
  test(
    'the release audit requires a sandbox and rejects unreviewed grants',
    () {
      for (final entitlements in <Map<String, dynamic>>[
        {},
        {'com.apple.security.app-sandbox': false},
        {
          'com.apple.security.app-sandbox': true,
          'com.apple.security.print': true,
        },
      ]) {
        expect(
          () => releaseSigningPolicy(distributionSigning, entitlements),
          throwsA(isA<ToolFailure>()),
        );
      }
    },
  );
  test(
    'debugging and injection entitlements and non-hardened signatures fail',
    () {
      for (final key in [
        'get-task-allow',
        'cs.debugger',
        'cs.allow-jit',
        'cs.allow-unsigned-executable-memory',
        'cs.allow-dyld-environment-variables',
        'cs.disable-executable-page-protection',
      ]) {
        expect(
          () => releaseSigningPolicy(localSigning, {
            ...localException,
            'com.apple.security.$key': true,
          }),
          throwsA(isA<ToolFailure>()),
        );
        expect(
          () => releaseSigningPolicy(localSigning, {
            ...localException,
            'com.apple.security.$key': 1,
          }),
          throwsA(isA<ToolFailure>()),
        );
      }
      expect(
        () => releaseSigningPolicy('flags=0x2(adhoc)', {}),
        throwsA(isA<ToolFailure>()),
      );
    },
  );
  test(
    'plist XML round trips escaped strings, arrays, booleans and binary data',
    () {
      final value = <String, dynamic>{
        'name': '<Bloat> & "local"',
        'enabled': true,
        'disabled': false,
        'count': 2,
        'values': ['a', 3],
        'data': Uint8List.fromList([0, 1, 255]),
        'date': DateTime.utc(2026, 11, 3),
      };
      expect(parsePlist(encodePlist(value)), value);
      expect(
        () => parsePlist(
          '<plist><dict><key>x</key><true/><key>x</key><false/></dict></plist>',
        ),
        throwsFormatException,
      );
    },
  );
  test('binary plist read retains typed data and dates', () async {
    if (!Platform.isMacOS) {
      markTestSkipped(_macosHostOnly);
      return;
    }
    final root = await Directory.systemTemp.createTemp('bloat-plist-test-');
    addTearDown(() => root.delete(recursive: true));
    final value = <String, dynamic>{
      'bytes': Uint8List.fromList([0, 2, 255]),
      'date': DateTime.utc(2026, 11, 3),
      'enabled': true,
    };
    final xml = File('${root.path}/info.xml'),
        binary = File('${root.path}/info.plist');
    await writePlist(xml, value);
    await runChecked([
      '/usr/bin/plutil',
      '-convert',
      'binary1',
      '-o',
      binary.path,
      '--',
      xml.path,
    ], quiet: true);
    expect(await readPlist(binary), value);
  });

  group('alpha audit', () {
    late Directory root, app;
    late File framework;
    const target = 'aarch64-apple-darwin';
    Map<String, Object> nativeReport({
      Set<String> targets = const {target},
    }) => {
      'abi': 17,
      'native_loader_matches_locked_source': true,
      'native_code_matches_locked_source': true,
      'native_sections_match_locked_source': true,
      'native_sections_sha256': {for (final target in targets) target: 'hash'},
      'native_code_sha256': {for (final target in targets) target: 'hash'},
      'external_build_paths_absent': true,
    };
    Directory bundledLicenses() => Directory(
      '${app.path}/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/licenses',
    );
    Future<void> writeLicenseAssets() async {
      final lock = File('${root.path}/packages/bloat_matrix/rust/Cargo.lock');
      await lock.create(recursive: true);
      await lock.writeAsString('locked native dependency fixture');
      final inventory = {
        'schema': 2,
        'checkout_inputs_sha256': {
          for (final path in nativeLicenseCheckoutInputs) path: null,
        },
        'targets': [target],
        'cargo_lock_sha256': sha256
            .convert(await lock.readAsBytes())
            .toString(),
        'packages': <Object>[],
      };
      final inventoryBytes = utf8.encode(jsonEncode(inventory));
      final inventoryFile = File('${root.path}/licenses/native/inventory.json');
      await inventoryFile.create(recursive: true);
      await inventoryFile.writeAsBytes(inventoryBytes);
      final notices = utf8.encode(
        jsonEncode({
          'schema': inventory['schema'],
          'targets': inventory['targets'],
          'cargo_lock_sha256': inventory['cargo_lock_sha256'],
          'licenses': [
            {
              'packages': ['Bloat'],
              'text': 'Fixture MIT notice',
            },
          ],
        }),
      );
      final archive = Archive()
        ..addFile(
          ArchiveFile('inventory.json', inventoryBytes.length, inventoryBytes),
        );
      final sources = ZipEncoder().encode(archive);
      for (final directory in [
        Directory('${root.path}/apps/bloat/assets/licenses'),
        bundledLicenses(),
      ]) {
        await directory.create(recursive: true);
        await File('${directory.path}/notices.json').writeAsBytes(notices);
        await File('${directory.path}/mpl-sources.zip').writeAsBytes(sources);
      }
    }

    setUp(() async {
      root = await Directory.systemTemp.createTemp('bloat-alpha-audit-');
      app = Directory('${root.path}/Bloat.app');
      framework = File(
        '${app.path}/Contents/Frameworks/App.framework/Versions/A/App',
      );
      await framework.create(recursive: true);
      final native = File(
        '${app.path}/Contents/Frameworks/bloat_core.framework/Versions/A/bloat_core',
      );
      await native.create(recursive: true);
      await native.writeAsString('mock bytes; never loaded');
      await writePlist(File('${app.path}/Contents/Info.plist'), {
        'CFBundleIdentifier': identity,
        'CFBundleExecutable': 'Bloat',
        'BloatMultiWindow': true,
      });
      await writeLicenseAssets();
    });
    tearDown(() => root.delete(recursive: true));
    test('implicit fixture startup is rejected before native audit', () async {
      var nativeCalls = 0;
      for (final mode in [null, false, 'NO', r'$(BLOAT_MULTI_WINDOW)']) {
        await writePlist(File('${app.path}/Contents/Info.plist'), {
          'CFBundleIdentifier': identity,
          'CFBundleExecutable': 'Bloat',
          'BloatMultiWindow': ?mode,
        });
        await expectLater(
          auditApplication(
            app,
            tools: SigningTools(root),
            nativeAudit: (_) async {
              nativeCalls++;
              return nativeReport();
            },
          ),
          throwsA(
            isA<ToolFailure>().having(
              (error) => error.message,
              'message',
              contains('production native window host'),
            ),
          ),
        );
      }
      expect(nativeCalls, 0);
    });
    test('Xcode YES startup setting is accepted', () async {
      await writePlist(File('${app.path}/Contents/Info.plist'), {
        'CFBundleIdentifier': identity,
        'CFBundleExecutable': 'Bloat',
        'BloatMultiWindow': 'YES',
      });
      final receipt = await auditApplication(
        app,
        tools: SigningTools(root),
        nativeAudit: (_) async => nativeReport(),
      );
      expect(receipt['fixture_entrypoints_absent'], isTrue);
    });
    test(
      'all known development families are rejected before native audit',
      () async {
        var nativeCalls = 0;
        for (final marker in [
          'BLOAT_STARTUP_READY',
          'BLOAT_IDLE_PREPARED',
          'BLOAT_SCALE_PREPARED',
          'BLOAT_RETENTION_START',
          'BLOAT_SLEEP_READY',
          'BLOAT_HISTORY_PREPARED',
          'BLOAT_NOTIFICATION_LIFECYCLE',
          'BLOAT_NOTIFICATION_LOCK_SCREEN',
          'BLOAT_GROWTH_EVENT',
          'BLOAT_ALPHA_UPGRADE_READY',
          'BLOAT_UI_PREVIEW_READY',
          'BLOAT_TEST_SERVER',
          'BLOAT_PROFILE_SOAK_SECONDS',
          'BLOAT_BROWSER_UI_READY',
          'BLOAT_THREAD_CAPTURE_READY',
          'BLOAT_NOTIFICATION_ACCEPTANCE',
          'BLOAT_WINDOWING_MODE',
          'BLOAT_WINDOWS_RESULT',
          'BLOAT_LINUX_WINDOWS_RESULT',
          'IntegrationTestWidgetsFlutterBinding',
        ]) {
          await framework.writeAsString('compiled fixture $marker');
          await expectLater(
            auditApplication(
              app,
              tools: SigningTools(root),
              nativeAudit: (_) async {
                nativeCalls++;
                return {};
              },
            ),
            throwsA(
              isA<ToolFailure>().having(
                (e) => e.message,
                'message',
                contains('fixture entry point'),
              ),
            ),
          );
        }
        expect(nativeCalls, 0);
      },
    );
    test(
      'normal entrypoint still requires the complete native audit',
      () async {
        await framework.writeAsString('normal application');
        var calls = 0;
        final receipt = await auditApplication(
          app,
          tools: SigningTools(root),
          nativeAudit: (_) async {
            calls++;
            return nativeReport();
          },
        );
        expect(calls, 1);
        expect(receipt['fixture_entrypoints_absent'], isTrue);
        expect(receipt['native_abi'], 17);
        expect((receipt['native_license_assets'] as Map)['targets'], [target]);
      },
    );
    for (final name in ['notices.json', 'mpl-sources.zip']) {
      for (final missing in [true, false]) {
        test(
          'rejects ${missing ? 'missing' : 'changed'} bundled $name',
          () async {
            final file = File('${bundledLicenses().path}/$name');
            if (missing) {
              await file.delete();
            } else {
              await file.writeAsBytes([...await file.readAsBytes(), 0]);
            }
            await expectLater(
              auditApplication(
                app,
                tools: SigningTools(root),
                nativeAudit: (_) async => nativeReport(),
              ),
              throwsA(isA<ToolFailure>()),
            );
          },
        );
      }
    }
    test(
      'rejects license assets generated against an earlier native lock',
      () async {
        await File('${root.path}/packages/bloat_matrix/rust/Cargo.lock')
            .writeAsString('updated native dependency fixture');
        await expectLater(
          auditApplication(
            app,
            tools: SigningTools(root),
            nativeAudit: (_) async => nativeReport(),
          ),
          throwsA(isA<ToolFailure>()),
        );
      },
    );
    test(
      'requires license coverage for every audited native architecture',
      () async {
        for (final targets in [
          <String>{},
          {target, 'x86_64-apple-darwin'},
        ]) {
          await expectLater(
            auditApplication(
              app,
              tools: SigningTools(root),
              nativeAudit: (_) async => nativeReport(targets: targets),
            ),
            throwsA(isA<ToolFailure>()),
          );
        }
      },
    );
  });
  test(
    'current standalone fixture sources have rejected retained markers',
    () async {
      for (final name in [
        'apps/bloat/lib/dev',
        'apps/bloat/integration_test',
      ]) {
        await for (final entity in Directory('${repoRoot.path}/$name').list()) {
          if (entity is! File || !entity.path.endsWith('.dart')) continue;
          final text = await entity.readAsString();
          if (!text.contains(' main(')) continue;
          expect(
            fixtureMarkers.any(text.contains),
            isTrue,
            reason: entity.path,
          );
        }
      }
    },
  );
  group('packaging output locks', () {
    late Directory root;
    late PackagingTools tools;
    setUp(() async {
      root = await Directory.systemTemp.createTemp('bloat-packaging-test-');
      tools = PackagingTools(root: root);
      final lock = File('${root.path}/packages/bloat_matrix/dnix.lock');
      await lock.create(recursive: true);
      await lock.writeAsString('{}');
    });
    tearDown(() => root.delete(recursive: true));
    test('a competing fixture prevents any build or promotion', () async {
      await withDesktopBuildLock(() async {
        await expectLater(
          TestPackager(tools).package(),
          throwsA(isA<ToolFailure>()),
        );
        expect(tools.events, isEmpty);
      }, root: root);
    }, onPlatform: macosBuildLock);
    test(
      'lock covers build, copy, all audits, promotion and final archive',
      () async {
        final result = await TestPackager(tools).package();
        expect(tools.events, [
          'build',
          'finalize',
          'audit',
          'copy',
          'audit',
          'audit',
          'archive',
        ]);
        expect(
          await File(result['archive'] as String).readAsString(),
          'mock archive',
        );
        expect(
          jsonDecode(
            await File('${root.path}/.tools/alpha/current/manifest.json')
                .readAsString(),
          )['native_abi'],
          17,
        );
        await withDesktopBuildLock(() async {}, root: root);
      },
      onPlatform: macosBuildLock,
    );
    test('DMG contains only the audited app and Applications link', () async {
      final result = await TestPackager(tools).package(dmg: true);
      expect(tools.events, [
        'build',
        'finalize',
        'audit',
        'copy',
        'audit',
        'audit',
        'copy',
        'audit',
        'create',
        'verify',
      ]);
      const name = 'Bloat-beta-macos-arm64.dmg';
      final folder = '${root.path}/.tools/alpha';
      expect(result['archive'], '$folder/$name');
      final bytes = await File('$folder/$name').readAsBytes();
      expect(jsonDecode(await File('$folder/archive.json').readAsString()), {
        'file': name,
        'sha256': sha256.convert(bytes).toString(),
        'bytes': bytes.length,
      });
    }, onPlatform: macosBuildLock);
    test(
      'a failed image check leaves the last archive and its receipt intact',
      () async {
        final folder = await Directory('${root.path}/.tools/alpha')
            .create(recursive: true);
        final image = await File('${folder.path}/Bloat-beta-macos-arm64.dmg')
            .writeAsString('known good');
        final receipt = await File('${folder.path}/archive.json')
            .writeAsString('prior receipt');
        tools.failImageVerification = true;
        await expectLater(
          TestPackager(tools).package(dmg: true),
          throwsA(
            isA<ToolFailure>().having(
              (e) => e.message,
              'message',
              'Damaged disk image',
            ),
          ),
        );
        expect(await image.readAsString(), 'known good');
        expect(await receipt.readAsString(), 'prior receipt');
        expect(
          await folder
              .list()
              .where((e) => e.path.contains('/.archive-'))
              .length,
          0,
        );
      },
      onPlatform: macosBuildLock,
    );
    test('running alpha removes the unused stage and does not promote', () async {
      tools.processList =
          '123 ${root.path}/.tools/alpha/current/Bloat.app/Contents/MacOS/Bloat';
      await expectLater(
        TestPackager(tools).package(),
        throwsA(
          isA<ToolFailure>().having(
            (e) => e.message,
            'message',
            contains('Close the local alpha'),
          ),
        ),
      );
      expect(
        await Directory('${root.path}/.tools/alpha/current').exists(),
        isFalse,
      );
      expect(
        await Directory('${root.path}/.tools/alpha')
            .list()
            .where((e) => e is Directory && e.path.contains('.stage-'))
            .length,
        0,
      );
    }, onPlatform: macosBuildLock);
  });
}
