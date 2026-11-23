import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'lib/desktop_acceptance.dart';
import 'lib/tool_runtime.dart';
import 'lib/test_process_liveness.dart';

class _ObservedLog implements File {
  _ObservedLog(this.file);
  final File file;
  RandomAccessFile? opened;
  @override
  String get path => file.path;
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      opened = await file.open(mode: mode);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test(
    'command deadline includes a child blocked on a full stdin pipe',
    () async {
      final temporary = await Directory.systemTemp.createTemp(
        'bloat-command-deadline-',
      );
      final child = File('${temporary.path}/child.dart');
      final identity = File('${temporary.path}/owned.pid');
      await child.writeAsString('''
import 'dart:async';
import 'dart:io';
void main(List<String> args) {
  File(args.single).writeAsStringSync('\$pid');
  Timer(const Duration(seconds: 60), () {});
}
''');
      void stopChild() {
        if (identity.existsSync()) {
          Process.killPid(
            int.parse(identity.readAsStringSync()),
            ProcessSignal.sigkill,
          );
        }
      }

      final fallback = Timer(const Duration(seconds: 3), stopChild);
      final watch = Stopwatch()..start();
      try {
        await expectLater(
          command(
            [Platform.resolvedExecutable, child.path, identity.path],
            input: 'x' * (4 * 1024 * 1024),
            timeout: const Duration(milliseconds: 300),
          ),
          throwsA(
            isA<ToolFailure>().having(
              (e) => e.message,
              'safe timeout',
              contains('timed out'),
            ),
          ),
        );
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      } finally {
        fallback.cancel();
        stopChild();
        await temporary.delete(recursive: true);
      }
    },
  );
  test(
    'command preserves captured streams, child pid, input and unchecked exit',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'bloat-command-parity-',
      );
      addTearDown(() => root.delete(recursive: true));
      final source = File('${root.path}/child.dart');
      await source.writeAsString(r'''
import 'dart:convert';import 'dart:io';
Future<void> main(List<String> args) async {
  final input=await stdin.transform(utf8.decoder).join();
  stdout.writeln(jsonEncode({'pid':pid,'bytes':input.length,'cwd':Directory.current.path}));
  stderr.writeln('separate stderr');exitCode=7;
}
''');
      // The Windows Dart CLI spawns a second VM. Launch that VM directly so
      // the PID reported by the fixture is the executable requested by command.
      final executable = Platform.isWindows
          ? File(Platform.resolvedExecutable).parent.uri
                .resolve('dartvm.exe')
                .toFilePath()
          : Platform.resolvedExecutable;
      final result = await command(
        [executable, source.path, 'private-argument-canary'],
        directory: root.path,
        input: 'private-input-canary',
        checked: false,
      );
      expect(result.exitCode, 7);
      expect(jsonDecode(result.stdout as String), {
        'pid': result.pid,
        'bytes': 'private-input-canary'.length,
        'cwd': await root.resolveSymbolicLinks(),
      });
      expect(result.stderr, 'separate stderr\n');
      await expectLater(
        command([
          Platform.resolvedExecutable,
          source.path,
          'private-argument-canary',
        ], input: 'private-input-canary'),
        throwsA(
          isA<ToolFailure>().having(
            (error) => error.message,
            'sanitized error',
            allOf(contains('exit 7'), isNot(contains('private-'))),
          ),
        ),
      );
    },
  );
  test(
    'output files receive both raw byte streams while captures remain empty',
    () async {
      final root = await Directory.systemTemp.createTemp('bloat-command-log-');
      addTearDown(() => root.delete(recursive: true));
      final source = File('${root.path}/child.dart');
      await source.writeAsString(r'''
import 'dart:io';
Future<void> main()async{stdout.add([0,255,10]);stderr.add([254]);await stdout.flush();await stderr.flush();}
''');
      final log = File('${root.path}/output');
      final result = await command([
        Platform.resolvedExecutable,
        source.path,
      ], output: log.path);
      expect(result.stdout, '');
      expect(result.stderr, '');
      expect(await log.readAsBytes(), unorderedEquals([0, 255, 10, 254]));
    },
  );
  test('invalid output path fails safely before starting the child', () async {
    final root = await Directory.systemTemp.createTemp('bloat-command-open-');
    addTearDown(() => root.delete(recursive: true));
    final source = File('${root.path}/child.dart');
    final marker = File('${root.path}/started');
    await source.writeAsString(
      "import 'dart:io';Future<void> main(List<String> args)async{await File(args.single).writeAsString('started');}",
    );
    await expectLater(
      command(
        [Platform.resolvedExecutable, source.path, marker.path],
        output: root.path,
        input: 'private-input-canary',
      ),
      throwsA(
        isA<ToolFailure>().having(
          (error) => error.message,
          'sanitized output failure',
          isNot(contains('private-input-canary')),
        ),
      ),
    );
    expect(await marker.exists(), isFalse);
  });
  test(
    'a real output-write failure settles safely and kills the child',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'bloat-command-write-',
      );
      addTearDown(() => root.delete(recursive: true));
      final source = File('${root.path}/child.dart');
      final identity = File('${root.path}/owned.pid');
      final gate = File('${root.path}/emit');
      await source.writeAsString(r'''
import 'dart:async';import 'dart:io';
Future<void> main(List<String> args)async{
  await File(args[0]+'.next').writeAsString('$pid');
  await File(args[0]+'.next').rename(args[0]);
  while(!await File(args[1]).exists()){await Future<void>.delayed(const Duration(milliseconds:10));}
  stdout.writeln('emit after real file closes');await stdout.flush();
  await Future<void>.delayed(const Duration(seconds:30));
}
''');
      final log = _ObservedLog(File('${root.path}/output'));
      final outside = Zone.current;
      final pending = IOOverrides.runZoned(
        () => command([
          Platform.resolvedExecutable,
          source.path,
          identity.path,
          gate.path,
        ], output: log.path),
        createFile: (path) =>
            path == log.path ? log : outside.run(() => File(path)),
      );
      final failure = expectLater(pending, throwsA(isA<ToolFailure>()));
      int? owned;
      try {
        final watch = Stopwatch()..start();
        while (!await identity.exists()) {
          if (watch.elapsed > const Duration(seconds: 5)) {
            throw StateError('The disposable child did not reach its gate.');
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        owned = int.parse(await identity.readAsString());
        await log.opened!.close();
        await gate.writeAsString('emit');
        await failure.timeout(const Duration(seconds: 3));
        expect(await processIsRunning(owned), isFalse);
      } finally {
        if (owned == null && identity.existsSync()) {
          owned = int.tryParse(identity.readAsStringSync());
        }
        if (owned != null) Process.killPid(owned, ProcessSignal.sigkill);
      }
    },
  );
}
