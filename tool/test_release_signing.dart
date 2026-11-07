import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import 'lib/build_tools.dart';
import 'lib/plist.dart';
import 'lib/tool_runtime.dart';
import 'package_alpha.dart';

const localSigning =
    'CodeDirectory flags=0x10002(adhoc,runtime)\nSignature=adhoc';
const distributionSigning =
    'CodeDirectory flags=0x10000(runtime)\nAuthority=Developer ID Application';
const localException = {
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
    if (command[1] == '-c') {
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

void main() {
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
        releaseSigningPolicy(
          distributionSigning,
          {},
        )['library_validation_enabled'],
        isTrue,
      );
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
      });
    });
    tearDown(() => root.delete(recursive: true));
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
            return {
              'abi': 17,
              'native_loader_matches_locked_source': true,
              'native_code_matches_locked_source': true,
              'native_sections_match_locked_source': true,
              'native_sections_sha256': <String, String>{},
              'native_code_sha256': <String, String>{},
              'external_build_paths_absent': true,
            };
          },
        );
        expect(calls, 1);
        expect(receipt['fixture_entrypoints_absent'], isTrue);
        expect(receipt['native_abi'], 17);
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
    });
    test(
      'lock covers build, copy, all audits, promotion and final archive',
      () async {
        final result = await TestPackager(tools).package();
        expect(tools.events, [
          'build',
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
    );
    test('running alpha retains the validated stage and does not promote', () async {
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
        1,
      );
    });
  });
}
