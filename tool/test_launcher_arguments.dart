import 'dart:io';

import 'package:test/test.dart';

import 'desktop_build.dart';
import 'lib/launcher_arguments.dart';
import 'lib/tool_runtime.dart';
import 'test_run_launcher.dart' show LauncherTools, runLauncher;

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

  test(
    'other hosts retain source-built guard and Flutter pass-through',
    () async {
      for (final arguments in [
        ['--use-application-binary=other.app'],
        ['--route', '--', '--use-application-binary=other.app'],
        ['--', '--use-application-binary=other.app'],
      ]) {
        final (result, calls) = await runLauncher(
          arguments: arguments,
          hostPlatform: 'Linux',
        );
        expect(result.exitCode, 2);
        expect(result.stderr, contains('source-built, verified application'));
        expect(calls, isEmpty);
      }
      final (result, calls) = await runLauncher(
        arguments: ['-d', 'linux'],
        hostPlatform: 'Linux',
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(calls, ['flutter --suppress-analytics run -d linux']);
    },
    onPlatform: unixLauncher,
  );

  final targetForms = <List<String>>[
    ['lib/dev/ui_preview.dart'],
    ['-tlib/dev/ui_preview.dart'],
    ['-t', 'lib/dev/ui_preview.dart'],
    ['--target=lib/dev/ui_preview.dart'],
    ['--target', 'lib/dev/ui_preview.dart'],
    ['--', 'lib/dev/ui_preview.dart'],
  ];

  for (final arguments in targetForms) {
    test('target and fixture verification agree for $arguments', () async {
      final root = await Directory.systemTemp.createTemp('bloat-target-args-');
      addTearDown(() => root.delete(recursive: true));
      final tools = LauncherTools(root: root);
      expect(await desktopBuild(['--release', ...arguments], tools: tools), 0);
      expect(tools.calls.first, [
        'flutter',
        'build',
        'macos',
        '--release',
        '--target=lib/dev/ui_preview.dart',
      ]);
      expect(
        tools.calls.where((call) => call.first == 'codesign').single.take(4),
        ['codesign', '--verify', '--deep', '--strict'],
      );
      expect(tools.calls.where((call) => call.first == 'dart'), isEmpty);
      expect(tools.calls.last.sublist(5), [
        '--device-id=macos',
        '--release',
        ...arguments,
      ]);
    }, onPlatform: unixLauncher);
  }

  test(
    'Flutter target precedence and option-value boundaries are retained',
    () {
      for (final arguments in [
        ['lib/dev/first.dart', '-t', 'lib/main.dart'],
        ['--target=lib/main.dart', 'lib/dev/last.dart'],
        ['-tlib/dev/first.dart', '-tlib/main.dart'],
        ['--route', 'settings.dart'],
        ['-D', 'CONFIG=settings.dart'],
        ['--dart-define-from-file', 'settings.dart'],
        ['--dart-entrypoint-args', 'settings.dart'],
      ]) {
        expect(MacosLaunchArguments.parse(arguments).target, 'lib/main.dart');
      }
      expect(MacosLaunchArguments.parse(['first', 'second']).target, 'first');
      expect(MacosLaunchArguments.parse(['-t=foo']).target, '=foo');
      expect(MacosLaunchArguments.parse(['--', '-tfoo']).target, '-tfoo');
      expect(
        MacosLaunchArguments.parse(['--route', '-dlinux']).device,
        'macos',
      );
    },
  );

  test(
    'only the actual application main receives application verification',
    () {
      final app = Directory.current;
      for (final target in [
        'lib/main.dart',
        './lib/main.dart',
        File.fromUri(app.uri.resolve('lib/main.dart')).path,
        'lib/dev/../main.dart',
      ]) {
        expect(
          MacosLaunchArguments.parse(['-t', target]).targetsMain(app),
          isTrue,
        );
      }
      for (final target in [
        '../other/lib/main.dart',
        File.fromUri(app.parent.uri.resolve('other/lib/main.dart')).path,
        'lib/dev/main.dart',
      ]) {
        expect(
          MacosLaunchArguments.parse(['-t', target]).targetsMain(app),
          isFalse,
        );
      }
    },
  );

  test(
    'define aliases, spaces, commas and repetitions reach the build intact',
    () async {
      final root = await Directory.systemTemp.createTemp('bloat-define-args-');
      addTearDown(() => root.delete(recursive: true));
      final tools = LauncherTools(root: root);
      final arguments = [
        '--release',
        '-DBLOAT_PREVIEW=true',
        '-D',
        'EXAMPLE=a b,c=d',
        '--DartDefines=THIRD=true',
        '--dart-define',
        'FOURTH=a b',
        '--dart-define-from-file=config one.json',
        '--dart-define-from-file',
        'config two.json',
        '--no-pub',
        '--no-track-widget-creation',
        '--flavor',
        'one two',
        '--route',
        '/account.dart',
      ];
      expect(await desktopBuild(arguments, tools: tools), 0);
      expect(tools.calls.first, [
        'flutter',
        'build',
        'macos',
        '--release',
        '--target=lib/main.dart',
        '--dart-define=BLOAT_PREVIEW=true',
        '--dart-define=EXAMPLE=a b,c=d',
        '--dart-define=THIRD=true',
        '--dart-define=FOURTH=a b',
        '--dart-define-from-file=config one.json',
        '--dart-define-from-file=config two.json',
        '--flavor=one two',
        '--no-pub',
        '--no-track-widget-creation',
      ]);
      expect(tools.calls.last.sublist(5), ['--device-id=macos', ...arguments]);
      expect(
        tools.calls.where((call) => call.first == 'dart').single,
        contains('--audit-app'),
      );
    },
    onPlatform: unixLauncher,
  );

  test('invalid or unsupported input fails before any command', () async {
    final root = await Directory.systemTemp.createTemp('bloat-invalid-args-');
    addTearDown(() => root.delete(recursive: true));
    for (final arguments in [
      ['-t'],
      ['-D'],
      ['--dart-define-from-file'],
      ['-d'],
      ['--target='],
      ['--unknown-option', 'lib/dev/probe.dart'],
      ['--build-name=1.0'],
      ['--build-number', '123'],
      ['--debug', '--profile'],
      ['--release', '--debug'],
      ['--use-application-binary=other.app'],
      ['-d=macos'],
      ['-d', 'all'],
      ['-d', 'MAC'],
      ['-d', ''],
    ]) {
      final tools = LauncherTools(root: root);
      await expectLater(
        desktopBuild(arguments, tools: tools),
        throwsA(isA<ToolFailure>()),
      );
      expect(tools.calls, isEmpty, reason: '$arguments');
    }
  });

  test('explicit device and repeated mode match Flutter selection', () {
    final plan = MacosLaunchArguments.parse([
      '--profile',
      '--profile',
      '-dlinux',
      '--device-id=macOS',
    ]);
    expect(plan.device, 'macos');
    expect(plan.mode, 'profile');
    expect(plan.runArguments, [
      '--profile',
      '--profile',
      '-dlinux',
      '--device-id=macOS',
    ]);
  });

  test('shell launcher builds and verifies every target spelling', () async {
    if (!Platform.isMacOS) {
      markTestSkipped(_macosHostOnly);
      return;
    }
    for (final arguments in targetForms) {
      final (result, calls) = await runLauncher(
        arguments: ['--release', ...arguments],
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(
        calls.first,
        contains('--release --target=lib/dev/ui_preview.dart'),
      );
      expect(calls.sublist(1, 3), ['finalize', 'fixture-audit']);
      expect(calls.last, contains('run --use-application-binary '));
      expect(calls.last, contains('/Release/Bloat.app'));
    }
  });

  test('shell routing cannot consume device-like option values', () async {
    if (!Platform.isMacOS) {
      markTestSkipped(_macosHostOnly);
      return;
    }
    for (final arguments in [
      ['--route', '-dlinux'],
      ['--dart-entrypoint-args', '-dlinux'],
      ['-D', '-dlinux'],
      ['--dart-entrypoint-args', '--', '-dmacos'],
      ['--', 'lib/dev/ui_preview.dart', '-dlinux'],
    ]) {
      final (result, calls) = await runLauncher(arguments: arguments);
      expect(result.exitCode, 0, reason: '$arguments: ${result.stderr}');
      expect(calls.first, startsWith('flutter build macos --debug '));
      expect(calls.last, contains('run --use-application-binary '));
    }
    final (result, calls) = await runLauncher(arguments: ['-d', 'linux']);
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(calls, ['flutter --suppress-analytics run -d linux']);
  });

  test(
    'shell forwards short defines and rejects unsupported input before build',
    () async {
      if (!Platform.isMacOS) {
        markTestSkipped(_macosHostOnly);
        return;
      }
      final (result, calls) = await runLauncher(
        arguments: ['--release', '-DBLOAT_PREVIEW=true'],
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(calls.first, contains('--dart-define=BLOAT_PREVIEW=true'));
      for (final arguments in [
        ['--target'],
        ['--release', '--debug'],
        ['--unknown'],
        ['-d'],
      ]) {
        final (result, calls) = await runLauncher(arguments: arguments);
        expect(result.exitCode, isNot(0));
        expect(calls, isEmpty);
      }
      final (help, helpCalls) = await runLauncher(arguments: ['--help']);
      expect(help.exitCode, 0, reason: '${help.stderr}');
      expect(help.stdout, contains('supported Flutter run arguments'));
      expect(helpCalls, isEmpty);
    },
  );
}
