import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'lib/build_tools.dart';
import 'lib/desktop_acceptance.dart';
import 'lib/macos_artifact.dart';
import 'lib/native_windows.dart';
import 'lib/tool_runtime.dart';

class _Call {
  _Call(this.command, this.directory, this.environment, this.log);
  final List<String> command;
  final Directory directory;
  final Map<String, String>? environment;
  final File? log;
}

class _ArtifactTools extends BuildTools {
  _ArtifactTools({required super.root, this.failAt, this.requireLock = false});
  final int? failAt;
  final bool requireLock;
  final calls = <_Call>[];

  Future<void> record(
    List<String> command,
    Directory? cwd,
    Map<String, String>? environment,
    File? log,
  ) async {
    if (requireLock) {
      await expectLater(
        withDesktopBuildLock(() async {}, root: root),
        throwsA(isA<ToolFailure>()),
      );
    }
    calls.add(_Call(command, cwd ?? root, environment, log));
    if (calls.length == failAt) {
      throw const ToolFailure('Injected artifact failure.');
    }
  }

  @override
  Future<ProcessResult> run(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
    bool quiet = false,
  }) async {
    await record(command, cwd, environment, null);
    return ProcessResult(0, 0, '', '');
  }

  @override
  Future<void> logged(
    List<String> command,
    File log, {
    Directory? cwd,
    Map<String, String>? environment,
    bool tee = false,
  }) => record(command, cwd, environment, log);
}

// Building the macOS artifact edits Info.plist with the host's /usr/bin/plutil.
const _macosHostOnly =
    'Builds the macOS artifact, which needs /usr/bin/plutil.';

void main() {
  const macosBuildLock = {
    'windows': Skip("Requires the macOS artifact workflow's POSIX build lock."),
  };

  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bloat-artifact-test-');
    addTearDown(() => root.delete(recursive: true));
  });

  for (final mode in ['debug', 'profile', 'release']) {
    test('$mode application verifies the correct artifact under its caller lock', () async {
      final tools = _ArtifactTools(root: root, requireLock: true);
      const environment = {'DEVELOPER_DIR': '/fixture/Xcode'};
      final app = await tools.locked(
        () => buildMacosArtifact(
          tools,
          mode: mode,
          kind: MacosArtifactKind.application,
          arguments: const ['--dart-define', 'EXAMPLE=a b'],
          environment: environment,
        ),
      );
      final product = '${mode[0].toUpperCase()}${mode.substring(1)}';
      expect(
        app,
        '${root.path}/apps/bloat/build/macos/Build/Products/$product/Bloat.app',
      );
      expect(tools.calls.map((call) => call.command), [
        [
          'flutter',
          'build',
          'macos',
          '--$mode',
          '--dart-define',
          'EXAMPLE=a b',
        ],
        [
          '/usr/bin/plutil',
          '-replace',
          'BloatMultiWindow',
          '-bool',
          'true',
          '$app/Contents/Info.plist',
        ],
        ['bash', 'tool/finalize_macos_app.sh', app],
        [
          'dart',
          if (mode == 'release') ...[
            'tool/package_alpha.dart',
            '--audit-app',
          ] else
            'packages/bloat_matrix/tool/audit_bundle.dart',
          app,
        ],
      ]);
      expect(tools.calls.first.directory.path, '${root.path}/apps/bloat');
      expect(
        tools.calls.skip(1).map((call) => call.directory),
        everyElement(root),
      );
      expect(
        tools.calls.skip(1).map((call) => call.environment),
        everyElement(environment),
      );
      expect(tools.calls.first.environment, {
        ...environment,
        nativeWindowsBuildSetting: 'YES',
      });
      await withDesktopBuildLock(() async {}, root: root);
    }, onPlatform: macosBuildLock);
  }

  test('alternate fixture source uses current tooling and only signature verification', () async {
    final tools = _ArtifactTools(root: root);
    final prior = Directory('${root.path}/prior checkout');
    final app = await buildMacosArtifact(
      tools,
      mode: 'release',
      kind: MacosArtifactKind.fixture,
      sourceRoot: prior,
      arguments: const [
        '--no-pub',
        '--target=lib/dev/alpha_upgrade_probe.dart',
      ],
    );
    expect(tools.calls.first.directory.path, '${prior.path}/apps/bloat');
    expect(tools.calls.first.command.skip(4), [
      '--no-pub',
      '--target=lib/dev/alpha_upgrade_probe.dart',
    ]);
    expect(app, startsWith('${prior.path}/apps/bloat/'));
    expect(tools.calls[1].directory, root);
    expect(tools.calls[1].command, [
      '/usr/bin/plutil',
      '-replace',
      'BloatMultiWindow',
      '-bool',
      'false',
      '$app/Contents/Info.plist',
    ]);
    expect(tools.calls[2].command, ['bash', 'tool/finalize_macos_app.sh', app]);
    expect(tools.calls.first.environment?[nativeWindowsBuildSetting], 'NO');
    expect(tools.calls.last.command, [
      'codesign',
      '--verify',
      '--deep',
      '--strict',
      app,
    ]);
    expect(tools.calls.where((call) => call.command.first == 'dart'), isEmpty);
  });

  test(
    'invalid mode and alternate normal source fail before any command',
    () async {
      final tools = _ArtifactTools(root: root);
      for (final (mode, source) in [('other', null), ('release', root)]) {
        await expectLater(
          buildMacosArtifact(
            tools,
            mode: mode,
            kind: MacosArtifactKind.application,
            sourceRoot: source,
          ),
          throwsA(isA<ToolFailure>()),
        );
      }
      expect(tools.calls, isEmpty);
    },
  );

  test('logged build and audit keep separate evidence destinations', () async {
    final tools = _ArtifactTools(root: root);
    final build = File('${root.path}/build.log'),
        audit = File('${root.path}/audit.log');
    await buildMacosArtifact(
      tools,
      mode: 'release',
      kind: MacosArtifactKind.application,
      arguments: const ['--no-pub', '--target=lib/main.dart'],
      buildLog: build,
      auditLog: audit,
    );
    expect(tools.calls.map((call) => call.log), [build, null, null, audit]);
    expect(tools.calls.first.command.skip(4), [
      '--no-pub',
      '--target=lib/main.dart',
    ]);
  });

  for (var stage = 1; stage <= 4; stage++) {
    test(
      'artifact failure at stage $stage prevents subsequent operations',
      () async {
        final tools = _ArtifactTools(root: root, failAt: stage);
        await expectLater(
          buildMacosArtifact(
            tools,
            mode: 'release',
            kind: MacosArtifactKind.application,
          ),
          throwsA(isA<ToolFailure>()),
        );
        expect(tools.calls, hasLength(stage));
      },
    );

    test(
      'normal restoration attempts Debug after primary stage $stage fails',
      () async {
        final tools = _ArtifactTools(
          root: root,
          failAt: stage,
          requireLock: true,
        );
        await expectLater(
          tools.locked(() => restoreNormalBuilds({}, 'release', tools: tools)),
          throwsA(isA<ToolFailure>()),
        );
        expect(tools.calls, hasLength(stage + 4));
        final debug = tools.calls.skip(stage).toList();
        expect(debug.first.command, [
          'flutter',
          'build',
          'macos',
          '--debug',
          '--target=lib/main.dart',
        ]);
        expect(debug[1].command.first, '/usr/bin/plutil');
        expect(debug[2].command.first, 'bash');
        expect(
          debug.last.command[1],
          'packages/bloat_matrix/tool/audit_bundle.dart',
        );
        expect(tools.calls.first.command.last, '--target=lib/main.dart');
      },
      onPlatform: macosBuildLock,
    );
  }

  test(
    'debug false restores only the requested mode, including failure',
    () async {
      for (final failure in [null, 1]) {
        final tools = _ArtifactTools(root: root, failAt: failure);
        final restore = restoreNormalBuilds(
          {},
          'profile',
          debug: false,
          tools: tools,
        );
        if (failure == null) {
          await restore;
        } else {
          await expectLater(restore, throwsA(isA<ToolFailure>()));
        }
        expect(tools.calls, hasLength(failure ?? 4));
        expect(
          tools.calls.where((call) => call.command.contains('--debug')),
          isEmpty,
        );
      }
    },
  );

  test('acceptance build, finalizer and verifier receive credentials only through private pipes', () async {
    if (!Platform.isMacOS) {
      markTestSkipped(_macosHostOnly);
      return;
    }
    final bin = await Directory('${root.path}/bin').create();
    final source = await Directory('${root.path}/source/apps/bloat')
        .create(recursive: true);
    final events = File('${root.path}/events');
    final reader = File('${root.path}/reader.dart');
    await reader.writeAsString(r'''
import 'dart:convert';
import 'dart:io';
Future<void> main(List<String> args) async {
  if (Platform.environment.containsKey('BLOAT_TEST_PASSWORD')) exit(31);
  final pipe = Platform.environment['BLOAT_FIXTURE_CREDENTIAL_PIPE'];
  if (pipe == null) exit(32);
  final values = jsonDecode(await File(pipe).readAsString()) as Map;
  if (values['BLOAT_TEST_PASSWORD'] != 'synthetic-artifact-canary') exit(33);
  if (args.first == 'flutter') {
    final plist = File('${Directory.current.path}/build/macos/Build/Products/Release/Bloat.app/Contents/Info.plist');
    await plist.parent.create(recursive: true);
    await plist.writeAsString('<plist version="1.0"><dict/></plist>');
  }
  await File(Platform.environment['BLOAT_ARTIFACT_EVENTS']!).writeAsString(
    '${jsonEncode({'stage': args.first, 'directory': Directory.current.path, 'private_pipe': true})}\n',
    mode: FileMode.append,
  );
}
''');
    for (final stage in ['flutter', 'bash', 'codesign']) {
      final executable = File('${bin.path}/$stage');
      await executable.writeAsString(
        '#!/bin/sh\nexec "\$BLOAT_ARTIFACT_DART" "\$BLOAT_ARTIFACT_READER" $stage\n',
      );
      PosixTools.instance.chmod(executable.path, 0x1c0);
    }
    final runner = File('${root.path}/runner.dart');
    await runner.writeAsString('''
import 'dart:io';
import ${jsonEncode(File('${repoRoot.path}/tool/lib/desktop_acceptance.dart').uri.toString())};
import ${jsonEncode(File('${repoRoot.path}/tool/fixture_credentials.dart').uri.toString())};
Future<void> main() async {
  try {
    await buildFixtureMacos(
      'release',
      target: 'lib/dev/fixture.dart',
      sourceRoot: Directory(${jsonEncode(source.parent.parent.path)}),
      environment: {...Platform.environment, 'BLOAT_TEST_PASSWORD': 'synthetic-artifact-canary'},
    );
  } finally {
    await cleanupFixtureCredentials();
  }
}
''');
    final result = await Process.run(
      Platform.resolvedExecutable,
      [
        '--packages=${repoRoot.path}/.dart_tool/package_config.json',
        runner.path,
      ],
      workingDirectory: repoRoot.path,
      environment: {
        ...Platform.environment,
        'HOME': root.path,
        'PATH': '${bin.path}:${Platform.environment['PATH']}',
        'BLOAT_ARTIFACT_DART': Platform.resolvedExecutable,
        'BLOAT_ARTIFACT_READER': reader.path,
        'BLOAT_ARTIFACT_EVENTS': events.path,
      },
    ).timeout(const Duration(seconds: 30));
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    final records = (await events.readAsLines())
        .map((line) => jsonDecode(line) as Map)
        .toList();
    expect(records.map((record) => record['stage']), [
      'flutter',
      'bash',
      'codesign',
    ]);
    expect(records.map((record) => record['private_pipe']), everyElement(true));
    expect(records.first['directory'], source.resolveSymbolicLinksSync());
    expect(
      records.skip(1).map((record) => record['directory']),
      everyElement(repoRoot.resolveSymbolicLinksSync()),
    );
    expect(
      '${result.stdout}${result.stderr}',
      isNot(contains('synthetic-artifact-canary')),
    );
  });

  test('native window fixture opt-in is stamped before signing', () async {
    final tools = _ArtifactTools(root: root);
    await buildMacosArtifact(
      tools,
      mode: 'debug',
      kind: MacosArtifactKind.fixture,
      nativeWindows: true,
      environment: {nativeWindowsBuildSetting: 'NO'},
    );
    expect(tools.calls.first.environment?[nativeWindowsBuildSetting], 'YES');
    expect(tools.calls[1].command[4], 'true');
    expect(tools.calls[2].command.first, 'bash');
    await expectLater(
      buildMacosArtifact(
        tools,
        mode: 'debug',
        kind: MacosArtifactKind.application,
        nativeWindows: false,
      ),
      throwsA(isA<ToolFailure>()),
    );
  });
}
