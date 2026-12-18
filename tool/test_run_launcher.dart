import 'dart:io';

import 'package:test/test.dart';

import 'desktop_build.dart';
import 'desktop_engine_test.dart';
import 'lib/build_tools.dart';
import 'lib/launcher_arguments.dart';
import 'lib/native_windows.dart';
import 'lib/plist.dart';
import 'lib/tool_runtime.dart';

class LauncherTools extends BuildTools {
  LauncherTools({required super.root, this.failure});
  final String? failure;
  final calls = <List<String>>[];
  final environments = <Map<String, String>?>[];
  Future<void> checked(List<String> command) async {
    await expectLater(
      withDesktopBuildLock(() async {}, root: root),
      throwsA(isA<ToolFailure>()),
    );
    calls.add(command);
    if (failure == 'build' &&
            command.first == 'flutter' &&
            command.contains('build') &&
            calls.length == 1 ||
        failure == 'finalize' && command.first == 'bash' ||
        failure == 'audit' && command.first == 'dart') {
      throw const ToolFailure('Injected command failure.');
    }
  }

  @override
  Future<ProcessResult> run(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
    bool quiet = false,
  }) async {
    environments.add(environment);
    await checked(command);
    return ProcessResult(0, 0, '', '');
  }

  @override
  Future<int> launch(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
    Duration? timeout,
  }) async {
    await checked(command);
    return 0;
  }
}

Future<(ProcessResult, List<String>)> runLauncher({
  String failure = '',
  List<String> arguments = const [],
  bool heldLock = false,
  String hostPlatform = 'Darwin',
}) async {
  final root = await Directory.systemTemp.createTemp('bloat-launch-test-');
  try {
    await Directory('${root.path}/tool/lib').create(recursive: true);
    await Directory('${root.path}/apps/bloat').create(recursive: true);
    await Directory('${root.path}/packages/bloat_matrix')
        .create(recursive: true);
    await File('${root.path}/AGENTS.md')
        .writeAsString('Isolated launcher fixture.');
    for (final name in [
      'run.sh',
      'desktop_build.dart',
      'lib/build_tools.dart',
      'lib/launcher_arguments.dart',
      'lib/managed_process.dart',
      'lib/windows_job.dart',
      'lib/process_group.dart',
      'lib/macos_artifact.dart',
      'lib/macos_signing.dart',
      'lib/native_windows.dart',
      'lib/tool_runtime.dart',
    ]) {
      await File('${repoRoot.path}/tool/$name').copy('${root.path}/tool/$name');
    }
    final bin = await Directory('${root.path}/bin').create();
    for (final mode in ['Debug', 'Profile', 'Release']) {
      final plist = File(
        '${root.path}/apps/bloat/build/macos/Build/Products/$mode/Bloat.app/Contents/Info.plist',
      );
      await plist.parent.create(recursive: true);
      await writePlist(plist, {'BloatMultiWindow': false});
    }
    final scripts = {
      'uname':
          '#!/bin/sh\nif [ "\$1" = -m ]; then echo arm64; else echo $hostPlatform; fi\n',
      'flutter': r'''#!/bin/sh
echo "flutter $*" >> "$BLOAT_LAUNCH_LOG"
if [ "$1" = build ]; then
  echo "build environment $DEVELOPER_DIR $FLUTTER_MACOS_ARM64_ONLY"
  [ "$BLOAT_LAUNCH_FAIL" != build ]
fi
''',
      'bash': '#!/bin/sh\necho finalize >> "\$BLOAT_LAUNCH_LOG"\n[ "\$BLOAT_LAUNCH_FAIL" != finalize ]\n',
      'codesign': '#!/bin/sh\necho fixture-audit >> "\$BLOAT_LAUNCH_LOG"\n[ "\$BLOAT_LAUNCH_FAIL" != audit ]\n',
      'dart': '#!/bin/sh\ncase "\$1" in */desktop_build.dart) exec "\$BLOAT_REAL_DART" --packages="\$BLOAT_PACKAGES" "\$@" ;; esac\necho audit >> "\$BLOAT_LAUNCH_LOG"\n[ "\$BLOAT_LAUNCH_FAIL" != audit ]\n',
      'python3': '#!/bin/sh\necho "An unmigrated wrapper attempted Python." >&2\nexit 99\n',
    };
    for (final entry in scripts.entries) {
      final file = File('${bin.path}/${entry.key}');
      await file.writeAsString(entry.value);
      PosixTools.instance.chmod(file.path, 0x1c0);
    }
    final log = File('${root.path}/calls');
    final environment = {
      ...Platform.environment,
      'PATH': '${bin.path}:${Platform.environment['PATH']}',
      'BLOAT_LAUNCH_LOG': log.path,
      'BLOAT_LAUNCH_FAIL': failure,
      'DEVELOPER_DIR': '/fixture/Xcode Side.app/Contents/Developer',
      'FLUTTER_MACOS_ARM64_ONLY': '',
      'BLOAT_REAL_DART': Platform.resolvedExecutable,
      'BLOAT_PACKAGES': '${repoRoot.path}/.dart_tool/package_config.json',
    };
    Future<ProcessResult> invoke() => Process.run('/bin/bash', [
      '${root.path}/tool/run.sh',
      ...arguments,
    ], environment: environment);
    final process = heldLock
        ? await withDesktopBuildLock(invoke, root: root)
        : await invoke();
    return (process, await log.exists() ? await log.readAsLines() : <String>[]);
  } finally {
    await root.delete(recursive: true);
  }
}

// These cases drive the macOS launcher path, which edits Info.plist with the
// host's /usr/bin/plutil. Linux launcher routing is covered separately.
const _macosHostOnly =
    'Drives the macOS launcher, which needs /usr/bin/plutil.';

void main() {
  const unixLauncher = {
    'windows': Skip(
      'Requires the Unix launcher or its POSIX desktop build lock.',
    ),
  };

  for (final file in [
    'tool/desktop_build.dart',
    'tool/package_alpha.dart',
    'tool/desktop_engine_test.dart',
    'tool/sdk_patches.dart',
    'packages/bloat_matrix/tool/audit_bundle.dart',
    'tool/test_oauth_manual_abi.dart',
    'tool/test_review_security.dart',
    'tool/test_matrix_federation.dart',
  ]) {
    test(
      'direct Dart CLI help for $file bootstraps without build hooks or legacy interpreters',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'bloat-cli-bootstrap-',
        );
        addTearDown(() => root.delete(recursive: true));
        final calls = File('${root.path}/calls');
        for (final name in [
          'python',
          'python3',
          'flutter',
          'bash',
          'nix',
          'codesign',
        ]) {
          if (Platform.isWindows) {
            await File('${root.path}/$name.cmd').writeAsString(
              '@echo off\r\necho $name>>"%BLOAT_BLOCKED_COMMANDS%"\r\nexit /b 99\r\n',
            );
            continue;
          }
          final file = File('${root.path}/$name');
          await file.writeAsString(
            '#!/bin/sh\necho "$name" >> "\$BLOAT_BLOCKED_COMMANDS"\nexit 99\n',
          );
          PosixTools.instance.chmod(file.path, 0x1c0);
        }
        final result = await Process.run(
          Platform.resolvedExecutable,
          ['${repoRoot.path}/$file', '--help'],
          workingDirectory: repoRoot.path,
          environment: {
            ...Platform.environment,
            'PATH': Platform.isWindows
                ? root.path
                : '${root.path}:/usr/bin:/bin',
            'BLOAT_BLOCKED_COMMANDS': calls.path,
          },
        );
        expect(result.exitCode, 0, reason: '$file: ${result.stderr}');
        expect(result.stdout, contains('Usage: dart'));
        expect(await calls.exists(), isFalse);
      },
    );
  }
  test('build, finalization and audit failures each prevent launch', () async {
    if (!Platform.isMacOS) {
      markTestSkipped(_macosHostOnly);
      return;
    }
    for (final stage in ['build', 'finalize', 'audit']) {
      final result = await runLauncher(failure: stage);
      expect(result.$1.exitCode, isNot(0));
      expect(result.$2.where((line) => line.contains(' run ')), isEmpty);
      expect(result.$2.length, {'build': 1, 'finalize': 2, 'audit': 3}[stage]);
    }
  });
  test('build flags and verified prebuilt release reach Flutter', () async {
    if (!Platform.isMacOS) {
      markTestSkipped(_macosHostOnly);
      return;
    }
    final result = await runLauncher(
      arguments: [
        '--release',
        '--target=lib/main.dart',
        '--dart-define=EXAMPLE=a b',
      ],
    );
    expect(result.$1.exitCode, 0, reason: '${result.$1.stderr}');
    expect(
      result.$1.stdout,
      contains(
        'build environment /fixture/Xcode Side.app/Contents/Developer true',
      ),
    );
    expect(
      result.$2.first,
      contains('--release --target=lib/main.dart --dart-define=EXAMPLE=a b'),
    );
    expect(result.$2.sublist(1, 3), ['finalize', 'audit']);
    expect(result.$2.last, contains('run --use-application-binary '));
    expect(result.$2.last, contains('/Release/Bloat.app'));
  });
  test('external application override never reaches tools', () async {
    final result = await runLauncher(
      arguments: ['--use-application-binary=other.app'],
    );
    expect(result.$1.exitCode, isNot(0));
    expect(result.$2, isEmpty);
  }, onPlatform: unixLauncher);
  test(
    'all and partial macOS selectors cannot bypass the verified gate',
    () async {
      for (final arguments in [
        ['-d', 'all'],
        ['--device-id', 'all'],
        ['--device-id=all'],
        ['-dall'],
        ['-d=all'],
        ['-d', 'mac'],
        ['-d', 'MAC'],
        ['-d', ''],
      ]) {
        final result = await runLauncher(arguments: arguments);
        expect(result.$1.exitCode, isNot(0));
        expect(result.$1.stderr, contains('use -d macos'));
        expect(result.$2, isEmpty);
      }
    },
    onPlatform: unixLauncher,
  );
  test('case-insensitive macOS selector still builds and audits', () async {
    if (!Platform.isMacOS) {
      markTestSkipped(_macosHostOnly);
      return;
    }
    final result = await runLauncher(arguments: ['-d', 'macOS']);
    expect(result.$1.exitCode, 0, reason: '${result.$1.stderr}');
    expect(result.$2.sublist(1, 3), ['finalize', 'audit']);
  });
  test(
    'real shared output contention prevents every launcher command',
    () async {
      final result = await runLauncher(heldLock: true);
      expect(result.$1.exitCode, isNot(0));
      expect(result.$1.stderr, contains('Another desktop build'));
      expect(result.$2, isEmpty);
    },
    onPlatform: unixLauncher,
  );
  test(
    'argument boundaries and lock ownership survive prebuilt handoff',
    () async {
      final root = await Directory.systemTemp.createTemp('bloat-build-test-');
      addTearDown(() => root.delete(recursive: true));
      final tools = LauncherTools(root: root);
      expect(
        await desktopBuild([
          '--dart-define',
          'EXAMPLE=a b',
          '--release',
        ], tools: tools),
        0,
      );
      expect(tools.calls.first.sublist(4), [
        '--target=lib/main.dart',
        '--dart-define=EXAMPLE=a b',
      ]);
      expect(tools.environments.first?[nativeWindowsBuildSetting], 'YES');
      expect(tools.calls[3].sublist(0, 3), [
        'dart',
        'tool/package_alpha.dart',
        '--audit-app',
      ]);
      expect(tools.calls.last, contains('--use-application-binary'));
      await withDesktopBuildLock(() async {}, root: root);
    },
    onPlatform: unixLauncher,
  );
  test(
    'custom fixture targets retain implicit startup and signature verification',
    () async {
      final root = await Directory.systemTemp.createTemp('bloat-target-test-');
      addTearDown(() => root.delete(recursive: true));
      for (final target in [
        ['--target=lib/dev/retention_probe.dart'],
        ['-t', 'integration_test/bridge_smoke_test.dart'],
      ]) {
        final tools = LauncherTools(root: root);
        expect(
          await launchMacos(
            MacosLaunchArguments.parse(['--release', ...target]),
            tools: tools,
          ),
          0,
        );
        expect(tools.environments.first?[nativeWindowsBuildSetting], 'NO');
        expect(
          tools.calls[1],
          containsAllInOrder(['BloatMultiWindow', '-bool', 'false']),
        );
        expect(tools.calls[3].take(4), [
          'codesign',
          '--verify',
          '--deep',
          '--strict',
        ]);
        expect(tools.calls.last, contains('--use-application-binary'));
      }
    },
    onPlatform: unixLauncher,
  );
  test(
    'engine wrapper forwards release selection to direct Dart CLI',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'bloat-engine-wrapper-',
      );
      addTearDown(() => root.delete(recursive: true));
      await Directory('${root.path}/tool').create();
      final bin = await Directory('${root.path}/bin').create();
      await File('${repoRoot.path}/tool/test_desktop_engines.sh')
          .copy('${root.path}/tool/test_desktop_engines.sh');
      final dart = File('${bin.path}/dart');
      await dart.writeAsString('#!/bin/sh\nprintf "%s\\n" "\$@"\n');
      PosixTools.instance.chmod(dart.path, 0x1c0);
      final blocked = File('${bin.path}/python3');
      await blocked.writeAsString(
        '#!/bin/sh\necho "An unmigrated wrapper attempted Python." >&2\nexit 99\n',
      );
      PosixTools.instance.chmod(blocked.path, 0x1c0);
      final result = await Process.run(
        '/bin/bash',
        ['${root.path}/tool/test_desktop_engines.sh', '--release'],
        environment: {
          ...Platform.environment,
          'PATH': '${bin.path}:${Platform.environment['PATH']}',
        },
      );
      expect((result.stdout as String).trim().split('\n'), [
        'tool/desktop_engine_test.dart',
        '--release',
      ]);
    },
    onPlatform: unixLauncher,
  );
  test('engine probe compiles the full plugin using the selected Xcode', () async {
    final root = await Directory.systemTemp.createTemp('bloat-engine-test-');
    addTearDown(() => root.delete(recursive: true));
    final source = Directory(
      '${root.path}/packages/desktop_services/macos/desktop_services/Sources/desktop_services',
    );
    await source.create(recursive: true);
    for (final name in ['Z.swift', 'A.swift', 'PrivacyInfo.xcprivacy']) {
      await File('${source.path}/$name').create();
    }
    final tools = LauncherTools(root: root);
    await desktopEngineTest(
      [],
      tools: tools,
      flutterSdk: '/tmp/flutter/bin/flutter',
    );
    final compile = tools.calls.indexWhere((call) => call.contains('swiftc'));
    expect(compile, isNonNegative);
    expect(tools.calls[compile].where((arg) => arg.startsWith(source.path)), [
      '${source.path}/A.swift',
      '${source.path}/Z.swift',
    ]);
    expect(
      tools.environments[compile]?['DEVELOPER_DIR'],
      Platform.environment['DEVELOPER_DIR'],
    );
  }, onPlatform: unixLauncher);

  test('clean engine checkout creates lock parent and preserves release on failure cleanup', () async {
    final root = await Directory.systemTemp.createTemp('bloat-engine-test-');
    addTearDown(() => root.delete(recursive: true));
    final tools = LauncherTools(root: root, failure: 'build');
    await expectLater(
      desktopEngineTest(
        ['--release'],
        tools: tools,
        flutterSdk: '/tmp/flutter/bin/flutter',
      ),
      throwsA(isA<ToolFailure>()),
    );
    expect(
      await File('${root.path}/.tools/matrix-desktop.lock').exists(),
      isTrue,
    );
    expect(tools.calls.first, contains('--release'));
    expect(tools.calls[1], [
      'flutter',
      'build',
      'macos',
      '--release',
      '--target=lib/main.dart',
    ]);
    expect(tools.calls.last.sublist(0, 3), [
      'dart',
      'tool/package_alpha.dart',
      '--audit-app',
    ]);
    await withDesktopBuildLock(() async {}, root: root);
  }, onPlatform: unixLauncher);
}
