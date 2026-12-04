import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'lib/tool_runtime.dart';
import 'lib/plist.dart';

const _stages = [
  'prepare',
  'drive',
  'profile-build',
  'profile-finalize',
  'profile-audit',
  'debug-build',
  'debug-finalize',
  'debug-audit',
];

Future<void> _waitFor(bool Function() ready) async {
  final watch = Stopwatch()..start();
  while (!ready()) {
    if (watch.elapsed > const Duration(seconds: 10)) {
      throw StateError(
        'The disposable profile command did not reach its gate.',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class _Invocation {
  _Invocation(this.process) {
    outDone = process.stdout.transform(utf8.decoder).forEach(out.write);
    errDone = process.stderr.transform(utf8.decoder).forEach(err.write);
  }
  final Process process;
  final out = StringBuffer(), err = StringBuffer();
  late final Future<void> outDone, errDone;

  Future<ProcessResult> finish() async {
    final code = await process.exitCode.timeout(const Duration(seconds: 30));
    await Future.wait([outDone, errDone]);
    return ProcessResult(process.pid, code, out.toString(), err.toString());
  }
}

class _ProfileFixture {
  _ProfileFixture(this.root);
  final Directory root;
  final owners = <_Invocation>[];
  File get events => File('${root.path}/events.jsonl');
  File file(String name) => File('${root.path}/$name');

  static Future<_ProfileFixture> create() async {
    final root = await Directory.systemTemp.createTemp(
      'bloat-profile-wrapper-',
    );
    final fixture = _ProfileFixture(root);
    addTearDown(fixture.close);
    await Directory('${root.path}/tool/lib').create(recursive: true);
    await Directory('${root.path}/apps/bloat').create(recursive: true);
    await Directory('${root.path}/packages/bloat_matrix')
        .create(recursive: true);
    await fixture
        .file('AGENTS.md')
        .writeAsString('Disposable profile wrapper test.');
    for (final name in [
      'profile_macos.sh',
      'profile_macos.dart',
      'fixture_credentials.dart',
      'lib/build_tools.dart',
      'lib/managed_process.dart',
      'lib/windows_job.dart',
      'lib/desktop_acceptance.dart',
      'lib/macos_artifact.dart',
      'lib/macos_signing.dart',
      'lib/native_windows.dart',
      'lib/plist.dart',
      'lib/process_group.dart',
      'lib/tool_runtime.dart',
    ]) {
      await File('${repoRoot.path}/tool/$name').copy('${root.path}/tool/$name');
    }
    final bin = await Directory('${root.path}/bin').create();
    for (final command in ['flutter', 'bash', 'dart']) {
      final script = File('${bin.path}/$command');
      await script.writeAsString('''#!/bin/sh
${command == 'dart' ? 'case "\$1" in */profile_macos.dart) exec "\$BLOAT_PROFILE_REAL_DART" --packages="\$BLOAT_PROFILE_PACKAGES" "\$@" ;; esac\n' : ''}exec "\$BLOAT_PROFILE_REAL_DART" --packages="\$BLOAT_PROFILE_PACKAGES" "\$BLOAT_PROFILE_CASE_ROOT/fake_tool.dart" $command "\$@"
''');
      PosixTools.instance.chmod(script.path, 0x1c0);
    }
    await fixture.file('fake_tool.dart').writeAsString(r'''
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'tool/lib/tool_runtime.dart';
import 'tool/lib/plist.dart';

Future<void> main(List<String> arguments) async {
  final environment = Platform.environment;
  final root = environment['BLOAT_PROFILE_CASE_ROOT']!;
  if (arguments.first == 'leaf') {
    File('$root/leaf.pid').writeAsStringSync('$pid');
    var ticks = 0;
    Timer.periodic(const Duration(milliseconds: 20), (_) {
      File('$root/heartbeat').writeAsStringSync('${++ticks}');
    });
    await Completer<void>().future;
    return;
  }
  final command = arguments.first, args = arguments.skip(1).toList();
  final String stage;
  if (command == 'flutter') {
    stage = args.first == '--version' ? 'prepare' : args.first == 'drive' ? 'drive'
      : args.contains('--profile') ? 'profile-build' : 'debug-build';
    if (args.first == 'build') {
      final mode = args.contains('--profile') ? 'Profile' : 'Debug';
      final plist = File('$root/apps/bloat/build/macos/Build/Products/$mode/Bloat.app/Contents/Info.plist');
      await plist.parent.create(recursive: true);
      await writePlist(plist, {'BloatMultiWindow': false});
    }
  } else {
    final mode = args.last.contains('/Profile/') ? 'profile' : 'debug';
    stage = '$mode-${command == 'bash' ? 'finalize' : 'audit'}';
  }
  var locked = false;
  try {
    await withDesktopBuildLock(() async {}, root: Directory(root));
  } on ToolFailure {
    locked = true;
  }
  final priorAlive = <int>[];
  if (stage.startsWith('profile-') || stage.startsWith('debug-')) {
    for (final name in ['drive.pid', 'leaf.pid']) {
      final file = File('$root/$name');
      if (!file.existsSync()) continue;
      final value = int.parse(file.readAsStringSync());
      if ((await Process.run('/bin/kill', ['-0', '$value'])).exitCode == 0) {
        priorAlive.add(value);
      }
    }
  }
  File('$root/events.jsonl').writeAsStringSync('${jsonEncode({
    'stage': stage,
    'arguments': args,
    'directory': Directory.current.resolveSymbolicLinksSync(),
    'locked': locked,
    'prior_alive': priorAlive,
    'developer': environment['DEVELOPER_DIR'],
    'arm64': environment['FLUTTER_MACOS_ARM64_ONLY'],
    'native_windows': environment['FLUTTER_XCODE_BLOAT_MULTI_WINDOW'],
    'hardened_runtime': environment['FLUTTER_XCODE_ENABLE_HARDENED_RUNTIME'],
    'output': environment['BLOAT_PROFILE_OUTPUT'],
  })}\n', mode: FileMode.append);
  if (!locked) exit(97);
  if (stage == 'prepare') {
    stdout.writeln('{"fixture":true}');
    stderr.writeln('metadata-warning');
  } else {
    stdout.writeln('$stage-out');
    stderr.writeln('$stage-err');
  }
  await stdout.flush();
  await stderr.flush();
  if (stage == environment['BLOAT_PROFILE_HOLD']) {
    final leaf = await Process.start(Platform.resolvedExecutable, [
      ...Platform.executableArguments, Platform.script.toFilePath(), 'leaf',
    ]);
    leaf.stdout.drain<void>();
    leaf.stderr.drain<void>();
    await leaf.stdin.close();
    while (!File('$root/heartbeat').existsSync()) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    File('$root/$stage.pid').writeAsStringSync('$pid');
    File('$root/ready').writeAsStringSync(stage);
    await leaf.exitCode;
  }
  final failures = jsonDecode(environment['BLOAT_PROFILE_FAILURES']!) as Map;
  exitCode = failures[stage] as int? ?? 0;
}
''');
    return fixture;
  }

  Future<_Invocation> start({
    Map<String, int> failures = const {},
    Map<String, String> environment = const {},
    String hold = '',
  }) async {
    final invocation = _Invocation(
      await Process.start(
        '/bin/bash',
        ['${root.path}/tool/profile_macos.sh'],
        workingDirectory: Directory.systemTemp.path,
        environment: {
          ...Platform.environment,
          'PATH': '${root.path}/bin:${Platform.environment['PATH']}',
          'DEVELOPER_DIR': '',
          'FLUTTER_MACOS_ARM64_ONLY': 'false',
          'BLOAT_PROFILE_OUTPUT': '/unused/parent/output',
          'BLOAT_PROFILE_SOAK_SECONDS': '',
          'BLOAT_PROFILE_IDLE_SECONDS': '',
          'BLOAT_PROFILE_FORMATTED': '',
          'BLOAT_PROFILE_CASE_ROOT': root.path,
          'BLOAT_PROFILE_REAL_DART': Platform.resolvedExecutable,
          'BLOAT_PROFILE_PACKAGES':
              '${repoRoot.path}/.dart_tool/package_config.json',
          'BLOAT_PROFILE_FAILURES': jsonEncode(failures),
          'BLOAT_PROFILE_HOLD': hold,
          ...environment,
        },
      ),
    );
    owners.add(invocation);
    return invocation;
  }

  Future<List<Map<String, dynamic>>> records() async => !await events.exists()
      ? []
      : (await events.readAsLines())
            .map((line) => Map<String, dynamic>.from(jsonDecode(line) as Map))
            .toList();

  Future<void> close() async {
    for (final owner in owners) {
      owner.process.kill(ProcessSignal.sigterm);
      try {
        await owner.process.exitCode.timeout(const Duration(seconds: 10));
      } on TimeoutException {
        owner.process.kill(ProcessSignal.sigkill);
      }
    }
    for (final name in ['drive.pid', 'leaf.pid']) {
      if (await file(name).exists()) {
        Process.killPid(
          int.parse(await file(name).readAsString()),
          ProcessSignal.sigkill,
        );
      }
    }
    for (final owner in owners) {
      await owner.process.exitCode;
      await Future.wait([owner.outDone, owner.errDone]);
    }
    await root.delete(recursive: true);
  }
}

// These cases run the real macOS profile wrapper, whose finalize stages edit
// Info.plist with the host's /usr/bin/plutil.
const _macosHostOnly =
    'Runs the macOS profile wrapper, which needs /usr/bin/plutil.';

void main() {
  const macosWrapper = {
    'windows': Skip(
      'Requires the macOS profiling shell wrapper and its POSIX tooling.',
    ),
  };

  for (final custom in [false, true]) {
    test(
      'real profile wrapper preserves ${custom ? 'custom' : 'default'} configuration and live output',
      () async {
        if (!Platform.isMacOS) {
          markTestSkipped(_macosHostOnly);
          return;
        }
        final fixture = await _ProfileFixture.create();
        final owner = await fixture.start(
          environment: custom
              ? {
                  'DEVELOPER_DIR': '/fixture/Xcode.app/Contents/Developer',
                  'BLOAT_PROFILE_SOAK_SECONDS': '123',
                  'BLOAT_PROFILE_IDLE_SECONDS': '17',
                  'BLOAT_PROFILE_FORMATTED': 'true',
                }
              : {},
        );
        final result = await owner.finish();
        expect(result.exitCode, 0, reason: '${result.stderr}');
        final calls = await fixture.records();
        expect(calls.map((call) => call['stage']), _stages);
        expect(calls.map((call) => call['locked']), everyElement(true));
        expect(calls.map((call) => call['arm64']), everyElement('true'));
        expect(
          calls.map((call) => call['developer']),
          everyElement(
            custom
                ? '/fixture/Xcode.app/Contents/Developer'
                : '/Applications/Xcode.app/Contents/Developer',
          ),
        );
        final drive = calls[1];
        expect(drive['native_windows'], 'NO');
        expect(drive['hardened_runtime'], 'NO');
        expect(
          [
            ...calls.take(1),
            ...calls.skip(2),
          ].map((call) => call['hardened_runtime']),
          everyElement(isNull),
        );
        expect(drive['arguments'], [
          'drive',
          '-d',
          'macos',
          '--profile',
          '--driver=test_driver/performance.dart',
          '--target=integration_test/performance_test.dart',
          '--dart-define=BLOAT_PROFILE_SOAK_SECONDS=${custom ? '123' : '60'}',
          '--dart-define=BLOAT_PROFILE_IDLE_SECONDS=${custom ? '17' : '30'}',
          '--dart-define=BLOAT_PROFILE_FORMATTED=${custom ? 'true' : 'false'}',
        ]);
        final checkout = fixture.root.resolveSymbolicLinksSync();
        expect(drive['directory'], '$checkout/apps/bloat');
        expect(calls.first['directory'], checkout);
        for (final call in calls.skip(2)) {
          expect(
            call['directory'],
            (call['stage'] as String).endsWith('-build')
                ? '$checkout/apps/bloat'
                : checkout,
          );
        }
        for (final index in [2, 5]) {
          expect(calls[index]['native_windows'], 'YES');
          expect(calls[index]['arguments'], [
            'build',
            'macos',
            index == 2 ? '--profile' : '--debug',
            '--target=lib/main.dart',
          ]);
        }
        for (final mode in ['Profile', 'Debug']) {
          final metadata = await readPlist(
            File(
              '$checkout/apps/bloat/build/macos/Build/Products/$mode/Bloat.app/Contents/Info.plist',
            ),
          );
          expect(metadata['BloatMultiWindow'], isTrue);
        }
        final output = calls.first['output'] as String;
        expect(output, startsWith('$checkout/.tools/performance/'));
        expect(output.split('/').last, matches(RegExp(r'^\d{8}T\d{6}Z$')));
        expect(calls.map((call) => call['output']), everyElement(output));
        expect(jsonDecode(await File('$output/flutter.json').readAsString()), {
          'fixture': true,
        });
        expect(result.stderr, contains('metadata-warning'));
        for (var index = 1; index < _stages.length; index++) {
          final stage = _stages[index];
          expect(result.stdout, contains('$stage-out'));
          expect(result.stderr, contains('$stage-err'));
          final logIndex = index + (index >= 3 ? 1 : 0) + (index >= 6 ? 1 : 0);
          final log = await File('$output/command-$logIndex.log')
              .readAsString();
          expect(log, contains('$stage-out'));
          expect(log, contains('$stage-err'));
        }
      },
    );
  }

  for (final (failures, expected, stages)
      in <(Map<String, int>, int, List<String>)>[
        ({'prepare': 19}, 19, ['prepare']),
        ({'drive': 23}, 23, _stages),
        ({'profile-build': 31}, 31, [..._stages.take(3), ..._stages.skip(5)]),
        (
          {'profile-finalize': 32},
          32,
          [..._stages.take(4), ..._stages.skip(5)],
        ),
        ({'profile-audit': 33}, 33, _stages),
        ({'debug-build': 41}, 41, _stages.take(6).toList()),
        (
          {'drive': 23, 'profile-build': 31, 'debug-build': 41},
          41,
          ['prepare', 'drive', 'profile-build', 'debug-build'],
        ),
        ({'profile-audit': 33, 'debug-audit': 43}, 43, _stages),
      ]) {
    test('real profile failure precedence: $failures', () async {
      if (!Platform.isMacOS) {
        markTestSkipped(_macosHostOnly);
        return;
      }
      final fixture = await _ProfileFixture.create();
      final result = await (await fixture.start(failures: failures)).finish();
      expect(result.exitCode, expected, reason: '${result.stderr}');
      expect((await fixture.records()).map((call) => call['stage']), stages);
      await withDesktopBuildLock(() async {}, root: fixture.root);
    });
  }

  test(
    'output preparation failure starts no commands or restoration',
    () async {
      final fixture = await _ProfileFixture.create();
      await Directory('${fixture.root.path}/.tools').create();
      await fixture.file('.tools/performance').writeAsString('not a directory');
      final result = await (await fixture.start()).finish();
      expect(result.exitCode, isNot(0));
      expect(await fixture.records(), isEmpty);
    },
    onPlatform: macosWrapper,
  );

  test(
    'a held desktop lock blocks the real wrapper before preparation',
    () async {
      final fixture = await _ProfileFixture.create();
      final result = await withDesktopBuildLock(
        () async => (await fixture.start()).finish(),
        root: fixture.root,
      );
      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('Another desktop build'));
      expect(await fixture.records(), isEmpty);
    },
    onPlatform: macosWrapper,
  );

  for (final signal in [ProcessSignal.sigint, ProcessSignal.sigterm]) {
    test(
      '$signal stops drive and its descendant before restoring under the lock',
      () async {
        if (!Platform.isMacOS) {
          markTestSkipped(_macosHostOnly);
          return;
        }
        final fixture = await _ProfileFixture.create();
        final owner = await fixture.start(hold: 'drive');
        await _waitFor(
          () =>
              fixture.file('ready').existsSync() &&
              owner.out.toString().contains('drive-out') &&
              owner.err.toString().contains('drive-err'),
        );
        await expectLater(
          withDesktopBuildLock(() async {}, root: fixture.root),
          throwsA(isA<ToolFailure>()),
        );
        expect(owner.process.kill(signal), isTrue);
        final result = await owner.finish();
        expect(
          result.exitCode,
          128 + signal.signalNumber,
          reason: '${result.stderr}',
        );
        final calls = await fixture.records();
        expect(calls.map((call) => call['stage']), _stages);
        for (final call in calls.skip(2)) {
          expect(
            call['prior_alive'],
            isEmpty,
            reason: '${call['stage']} began before drive stopped',
          );
          expect(call['locked'], true);
        }
        await withDesktopBuildLock(() async {
          final heartbeat = await fixture.file('heartbeat').readAsString();
          await Future<void>.delayed(const Duration(milliseconds: 100));
          expect(await fixture.file('heartbeat').readAsString(), heartbeat);
        }, root: fixture.root);
      },
      skip: Platform.isWindows,
    );
  }
}
