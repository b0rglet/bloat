import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:test/test.dart';

import 'lib/build_tools.dart';
import 'lib/desktop_acceptance.dart' show OwnedProcess;
import 'lib/managed_process.dart' show findPs;
import 'lib/tool_runtime.dart';

final _kill = DynamicLibrary.process()
    .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
      'kill',
    );
final _group = DynamicLibrary.process()
    .lookupFunction<Int32 Function(), int Function()>('getpgrp');

Future<void> _until(bool Function() ready) async {
  final watch = Stopwatch()..start();
  while (!ready()) {
    if (watch.elapsed > const Duration(seconds: 10)) {
      throw StateError('Synthetic process did not reach its readiness gate.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<bool> _running(int process) async {
  final status = await Process.run(findPs(), ['-p', '$process', '-o', 'stat=']);
  final value = (status.stdout as String).trim();
  return value.isNotEmpty && !value.startsWith('Z');
}

String _quote(String value) => "'${value.replaceAll("'", "'\"'\"'")}'";

class _Fixture {
  _Fixture(this.root, this.source);
  final Directory root;
  final File source;
  final _owners = <Process>[];
  final _pipes = <Future<void>>[];
  final errors = StringBuffer();

  File file(String name) => File('${root.path}/$name');
  List<String> command(String mode) => [
    Platform.resolvedExecutable,
    '--packages=${repoRoot.path}/.dart_tool/package_config.json',
    source.path,
    mode,
    root.path,
  ];

  static Future<_Fixture> create() async {
    final root = await Directory.systemTemp.createTemp('bloat-process-owner-');
    final source = File('${root.path}/fixture.dart');
    String library(String name) =>
        jsonEncode(File('${repoRoot.path}/tool/lib/$name.dart').uri.toString());
    await source.writeAsString(
      '''
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import ${library('build_tools')};
import ${library('desktop_acceptance')} show OwnedProcess;
import ${library('tool_runtime')};
const packageConfig = ${jsonEncode('${repoRoot.path}/.dart_tool/package_config.json')};
const checkout = ${jsonEncode(repoRoot.path)};
'''
      r'''
void publish(String path, String value) {
  File('$path.next').writeAsStringSync(value);
  File('$path.next').renameSync(path);
}

void record(String root, String name) {
  final group = DynamicLibrary.process()
      .lookupFunction<Int32 Function(), int Function()>('getpgrp')();
  publish('$root/$name.json', jsonEncode({'pid': pid, 'group': group}));
}

Future<void> main(List<String> args) async {
  // Fixture lock/output directories are temporary; tooling source resolution
  // still uses the real checkout when an inner fixture starts another tool.
  Directory.current = checkout;
  final mode = args[0], root = args[1];
  List<String> command(String child) => [Platform.resolvedExecutable,
    '--packages=$packageConfig', Platform.script.toFilePath(), child, root];
  if (mode == 'leaf') {
    ProcessSignal.sigterm.watch().listen((_) {});
    record(root, 'leaf');
    var count = 0;
    Timer.periodic(const Duration(milliseconds: 20), (_) {
      publish('$root/heartbeat', '${++count}');
    });
    await Completer<void>().future;
  } else if (mode == 'tree') {
    record(root, 'child');
    final args = command('leaf');
    final leaf = await Process.start(args.first, args.skip(1).toList());
    leaf.stdout.drain<void>();
    leaf.stderr.drain<void>();
    await leaf.stdin.close();
    await leaf.exitCode;
  } else if (mode == 'tty-child') {
    publish('$root/tty.json', jsonEncode({
      'stdin': stdin.hasTerminal, 'stdout': stdout.hasTerminal}));
  } else if (mode == 'tty-owner') {
    exitCode = await BuildTools(root: Directory(root)).launch(command('tty-child'));
  } else {
    record(root, mode == 'inner' ? 'inner' : 'owner');
    final tools = BuildTools(root: Directory(root));
    Future<void> action() async {
      publish('$root/starting', 'ready');
      if (mode == 'owned' || mode == 'inner') {
        final process = await OwnedProcess.start(command('tree'),
            credentials: false, newSession: true);
        publish('$root/${mode == 'inner' ? 'inner-' : ''}wrapper.json',
            jsonEncode({'pid': process.pid, 'group': process.pid}));
        try {
          await process.lines.drain<void>();
          await process.exitCode;
        } finally {
          await process.stop(timeout: const Duration(milliseconds: 200));
        }
      } else {
        final args = command(mode == 'nested' ? 'inner' : 'tree');
        switch (mode) {
          case 'result': await tools.result(args);
          case 'launch': await tools.launch(args);
          case 'logged': await tools.logged(args, File('$root/build.log'));
          default: await tools.run(args);
        }
      }
    }
    if (mode == 'inner') {
      await toolMain(() => withFileLock(File('$root/inner.lock'), action));
    } else if (mode == 'owned') {
      await toolMain(() => tools.locked(action));
    } else {
      exitCode = await reportTool(() => tools.locked(action));
    }
  }
}
''',
    );
    return _Fixture(root, source);
  }

  Future<Process> start(String mode, {bool terminal = false}) async {
    final args = terminal
        ? [
            '/usr/bin/script', '-q', '/dev/null', '/bin/sh', '-c',
            // A headless PTY starts with zero rows/columns; Dart's stdout
            // terminal detection requires usable terminal dimensions too.
            'stty rows 24 cols 80 && exec ${command(mode).map(_quote).join(' ')}',
          ]
        : command(mode);
    final process = await Process.start(args.first, args.skip(1).toList());
    _owners.add(process);
    _pipes.addAll([
      process.stdout.drain<void>(),
      process.stderr.transform(utf8.decoder).forEach(errors.write),
    ]);
    return process;
  }

  List<Map<String, dynamic>> records() => root
      .listSync()
      .whereType<File>()
      .where((file) => file.path.endsWith('.json'))
      .map(
        (file) => jsonDecode(file.readAsStringSync()) as Map<String, dynamic>,
      )
      .where((value) => value.containsKey('pid'))
      .toList();

  Future<void> expectStopped({int? except}) async {
    for (final record in records()) {
      if (record['pid'] == except) continue;
      expect(
        await _running(record['pid'] as int),
        isFalse,
        reason: 'Synthetic process ${record['pid']} outlived ownership.',
      );
    }
  }

  Future<void> onFirstAvailableLock(Future<void> Function() check) async {
    final watch = Stopwatch()..start();
    while (true) {
      var acquired = false;
      try {
        await BuildTools(root: root).locked(() async {
          acquired = true;
          await check();
        });
        return;
      } on ToolFailure catch (error) {
        if (acquired ||
            error.message !=
                'Another desktop build or fixture owns the shared build outputs.') {
          rethrow;
        }
      }
      if (watch.elapsed > const Duration(seconds: 10)) {
        throw StateError('Cancelled owner did not release its build lock.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<void> dispose() async {
    // Test cleanup also runs against the unfixed implementation. Target only
    // PIDs/groups published by this fixture, never the test runner's group.
    final processes = records();
    for (final group
        in processes.map((value) => value['group'] as int).toSet()) {
      if (group > 1 && group != _group()) {
        _kill(-group, ProcessSignal.sigkill.signalNumber);
      }
    }
    for (final record in processes) {
      Process.killPid(record['pid'] as int, ProcessSignal.sigkill);
    }
    for (final process in _owners) {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
      await process.stdin.close();
    }
    await Future.wait(_pipes).timeout(const Duration(seconds: 5));
    await root.delete(recursive: true);
  }
}

void main() {
  group('process ownership', () {
    late _Fixture fixture;
    setUp(() async {
      fixture = await _Fixture.create();
      addTearDown(fixture.dispose);
    });

    for (final (mode, signal) in [
      ('run', ProcessSignal.sigterm),
      ('run', ProcessSignal.sigint),
      ('run', ProcessSignal.sighup),
      ('result', ProcessSignal.sigterm),
      ('launch', ProcessSignal.sigterm),
      ('logged', ProcessSignal.sigterm),
      ('owned', ProcessSignal.sigterm),
      ('owned', ProcessSignal.sigint),
      ('nested', ProcessSignal.sigterm),
    ]) {
      test('$mode handles $signal before releasing its build lock', () async {
        final owner = await fixture.start(mode);
        await _until(() => fixture.file('heartbeat').existsSync());
        await expectLater(
          BuildTools(root: fixture.root).locked(() async {}),
          throwsA(isA<ToolFailure>()),
        );
        expect(owner.kill(signal), isTrue);
        await fixture.onFirstAvailableLock(() async {
          // Observe the first available lock before waiting for owner exit.
          // The outer owner may still be finishing, but its children must stop.
          await fixture.expectStopped(except: owner.pid);
          final before = fixture.file('heartbeat').readAsStringSync();
          await Future<void>.delayed(const Duration(milliseconds: 150));
          expect(fixture.file('heartbeat').readAsStringSync(), before);
        });
        final code = await owner.exitCode.timeout(const Duration(seconds: 10));
        expect(
          code,
          128 + signal.signalNumber,
          reason: fixture.errors.toString(),
        );
        await fixture.expectStopped();
      });
    }

    for (final exitedLeader in [false, true]) {
      test(
        exitedLeader
            ? 'stop reaches a descendant after its wrapper already exited'
            : 'stop escalates when the wrapper exits but its leaf ignores TERM',
        () async {
          final args = exitedLeader
              ? [
                  '/bin/sh',
                  '-c',
                  '${fixture.command('leaf').map(_quote).join(' ')} </dev/null >/dev/null 2>&1 &',
                ]
              : fixture.command('tree');
          final process = await OwnedProcess.start(
            args,
            credentials: false,
            newSession: true,
          );
          final output = process.lines.drain<void>();
          addTearDown(() async {
            _kill(-process.pid, ProcessSignal.sigkill.signalNumber);
            process.process.kill(ProcessSignal.sigkill);
            await process.exitCode;
            await output;
            await process.process.stdin.close();
          });
          await _until(() => fixture.file('heartbeat').existsSync());
          if (exitedLeader) {
            expect(
              await process.exitCode.timeout(const Duration(seconds: 5)),
              0,
            );
          }
          expect(await _running(fixture.records().first['pid'] as int), isTrue);
          await Future.wait([
            process.stop(timeout: const Duration(milliseconds: 200)),
            process.stop(timeout: const Duration(milliseconds: 200)),
          ]).timeout(const Duration(seconds: 5));
          await fixture.expectStopped();
        },
      );
    }

    test(
      'cancellation during command startup leaves no delayed child',
      () async {
        final owner = await fixture.start('run');
        await _until(() => fixture.file('starting').existsSync());
        expect(owner.kill(ProcessSignal.sigterm), isTrue);
        await fixture.onFirstAvailableLock(() async {
          await fixture.expectStopped(except: owner.pid);
          await Future<void>.delayed(const Duration(milliseconds: 250));
          await fixture.expectStopped(except: owner.pid);
        });
        final code = await owner.exitCode.timeout(const Duration(seconds: 10));
        expect(code, 143, reason: fixture.errors.toString());
        await fixture.expectStopped();
      },
    );

    test('interactive launch preserves terminal stdin and stdout', () async {
      final owner = await fixture.start('tty-owner', terminal: true);
      expect(await owner.exitCode.timeout(const Duration(seconds: 10)), 0);
      expect(jsonDecode(fixture.file('tty.json').readAsStringSync()), {
        'stdin': true,
        'stdout': true,
      });
    }, skip: !Platform.isMacOS);
  }, skip: Platform.isWindows);

  group('ps lookup', () {
    late Directory root, bin;
    late File marker;
    setUp(() async {
      root = await Directory.systemTemp.createTemp('bloat-ps-lookup-');
      addTearDown(() => root.delete(recursive: true));
      bin = await Directory('${root.path}/bin').create();
      marker = File('${root.path}/ps-calls');
      // A PATH-only ps that records each inspection, as on NixOS.
      final wrapper = File('${bin.path}/ps');
      await wrapper.writeAsString(
        '#!/bin/sh\n'
        'printf "%s\\n" "\$*" >> ${_quote(marker.path)}\n'
        'exec ${_quote(findPs())} "\$@"\n',
      );
      expect((await Process.run('chmod', ['755', wrapper.path])).exitCode, 0);
    });

    test('takes the first executable ps in PATH order', () async {
      final plain = await Directory('${root.path}/plain').create();
      await File('${plain.path}/ps').writeAsString('not executable');
      final nested = await Directory('${root.path}/nested/ps')
          .create(recursive: true);
      final missing = '${root.path}/missing/ps';
      expect(
        findPs(
          // The relative entry resolves to bin from any directory.
          path:
              '${'../' * 64}${bin.path.substring(1)}:${root.path}/none:'
              '${plain.path}:'
              '${nested.parent.path}:${bin.path}:/bin:/usr/bin',
          fallbacks: [missing],
        ),
        '${bin.path}/ps',
      );
      expect(findPs(path: bin.path, fallbacks: const []), '${bin.path}/ps');
      expect(
        () => findPs(path: '${plain.path}:relative', fallbacks: [missing]),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            allOf(contains('Could not find ps'), contains(missing)),
          ),
        ),
      );
    });

    test('stops a live process group with ps found only on PATH', () async {
      final script = File('${root.path}/stop.dart');
      await script.writeAsString('''
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import ${jsonEncode(File('${repoRoot.path}/tool/lib/managed_process.dart').uri.toString())};
Future<void> main() async {
  final owned = await ManagedProcess.start(
    ['/bin/sh', '-c', r'echo \$\$; exec sleep 30'],
    directory: ${jsonEncode(root.path)},
    groupWrapper: ${jsonEncode('${repoRoot.path}/tool/lib/process_group.dart')},
  );
  final lines = owned.process.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter());
  final leaf = await lines.first;
  unawaited(owned.process.stderr.drain<void>());
  stdout.writeln('leaf \$leaf');
  await owned.stop();
  stdout.writeln('stopped');
}
''');
      final path = Platform.environment['PATH'] ?? '';
      final result = await Process.run(
        Platform.resolvedExecutable,
        [
          '--packages=${repoRoot.path}/.dart_tool/package_config.json',
          script.path,
        ],
        environment: {'PATH': '${bin.path}:$path'},
      ).timeout(const Duration(seconds: 60));
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final output = const LineSplitter().convert(result.stdout as String);
      expect(output.last, 'stopped', reason: '${result.stderr}');
      final leaf = int.parse(output.first.substring('leaf '.length));
      expect(await _running(leaf), isFalse);
      expect(
        await marker.exists() ? await marker.readAsLines() : <String>[],
        isNotEmpty,
        reason: 'Cleanup must inspect the group with the PATH ps.',
      );
    });
  }, skip: Platform.isWindows);
}
