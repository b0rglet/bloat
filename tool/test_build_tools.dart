import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'lib/build_tools.dart';
import 'lib/test_process_liveness.dart';
import 'lib/tool_runtime.dart';
import 'lib/windows_job.dart';

// Delegate to the real file, retaining its real handle so a test can reproduce
// an I/O failure after the build has begun without filling the system disk.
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

Future<void> waitFor(bool Function() ready) async {
  final watch = Stopwatch()..start();
  while (!ready()) {
    if (watch.elapsed > const Duration(seconds: 20)) {
      throw StateError('The disposable child did not reach its test gate.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  late Directory root;
  setUp(() async {
    ensurePrivateUmask();
    root = await Directory.systemTemp.createTemp('bloat-build-tools-test-');
    addTearDown(() => root.delete(recursive: true));
  });

  test('a real log-open failure starts no build process', () async {
    final marker = File('${root.path}/started');
    final source = File('${root.path}/child.dart');
    await source.writeAsString(
      "import 'dart:io'; Future<void> main(List<String> args)async{await File(args.single).writeAsString('started');}",
    );
    await expectLater(
      BuildTools(root: root).logged([
        Platform.resolvedExecutable,
        source.path,
        marker.path,
      ], File(root.path)),
      throwsA(isA<FileSystemException>()),
    );
    expect(await marker.exists(), isFalse);
  });

  test(
    'both actual output streams drain completely into a single log',
    () async {
      final source = File('${root.path}/output.dart');
      await source.writeAsString(r'''
import 'dart:io';
Future<void> main() async {
  for(var i=0;i<4000;i++){stdout.writeln('out:$i');stderr.writeln('err:$i');}
  await stdout.flush();await stderr.flush();
}
''');
      final log = File('${root.path}/build.log');
      await BuildTools(root: root)
          .logged([Platform.resolvedExecutable, source.path], log)
          .timeout(const Duration(seconds: 10));
      final lines = const LineSplitter().convert(await log.readAsString());
      expect(lines.toSet(), {
        for (var i = 0; i < 4000; i++) ...['out:$i', 'err:$i'],
      });
      expect(lines, hasLength(8000));
    },
  );

  test(
    'a real log-write failure terminates the owned child and grandchild',
    () async {
      final source = File('${root.path}/tree.dart');
      final parentPid = File('${root.path}/child.pid');
      final leafPid = File('${root.path}/grandchild.pid');
      final gate = File('${root.path}/emit');
      await source.writeAsString(r'''
import 'dart:async'; import 'dart:io';
Future<void> main(List<String> args) async {
  if(args.first=='leaf'){
    await File(args[1]+'.next').writeAsString('$pid');
    await File(args[1]+'.next').rename(args[1]);
    await Future<void>.delayed(const Duration(seconds:30));return;
  }
  final leaf=await Process.start(Platform.resolvedExecutable,[Platform.script.toFilePath(),'leaf',args[1]]);
  leaf.stdout.drain<void>();leaf.stderr.drain<void>();await leaf.stdin.close();
  while(!await File(args[1]).exists()){await Future<void>.delayed(const Duration(milliseconds:10));}
  await File(args[0]+'.next').writeAsString('$pid');
  await File(args[0]+'.next').rename(args[0]);
  while(!await File(args[2]).exists()){await Future<void>.delayed(const Duration(milliseconds:10));}
  stdout.writeln('now-write-the-log');await stdout.flush();
  await Future<void>.delayed(const Duration(seconds:30));
}
''');
      final log = _ObservedLog(File('${root.path}/build.log'));
      final build = BuildTools(root: root).logged([
        Platform.resolvedExecutable,
        source.path,
        parentPid.path,
        leafPid.path,
        gate.path,
      ], log);
      final expectedFailure = expectLater(build, throwsA(isA<ToolFailure>()));
      int? child, leaf;
      try {
        await waitFor(() => parentPid.existsSync() && leafPid.existsSync());
        child = int.parse(await parentPid.readAsString());
        leaf = int.parse(await leafPid.readAsString());
        await log.opened!.close();
        await gate.writeAsString('emit');
        await expectedFailure.timeout(const Duration(seconds: 5));
        final watch = Stopwatch()..start();
        while ((await processIsRunning(child) ||
                await processIsRunning(leaf)) &&
            watch.elapsed < const Duration(seconds: 3)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(await processIsRunning(child), isFalse);
        expect(await processIsRunning(leaf), isFalse);
      } finally {
        if (child != null) Process.killPid(child, ProcessSignal.sigkill);
        if (leaf != null) Process.killPid(leaf, ProcessSignal.sigkill);
      }
    },
  );

  test('Windows reaps descendants after their launcher exits', () async {
    final source = File('${root.path}/early_exit.dart');
    final marker = File('${root.path}/leaf.pid');
    await source.writeAsString(r"""
import 'dart:async';
import 'dart:io';
Future<void> main(List<String> args) async {
  final marker = File(args.first);
  if (args.length > 1) {
    marker.writeAsStringSync('$pid');
    Timer(const Duration(seconds: 30), () {});
    return;
  }
  await Process.start(Platform.resolvedExecutable,
      [Platform.script.toFilePath(), marker.path, 'leaf'], mode: ProcessStartMode.detached);
  while (!marker.existsSync()) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
""");
    try {
      await BuildTools(root: root)
          .logged([
            Platform.resolvedExecutable,
            source.path,
            marker.path,
          ], File('${root.path}/launcher.log'))
          .timeout(const Duration(seconds: 10));
      expect(
        await processIsRunning(int.parse(await marker.readAsString())),
        isFalse,
      );
    } finally {
      if (marker.existsSync()) {
        final leaf = int.parse(marker.readAsStringSync());
        if (await processIsRunning(leaf)) {
          Process.killPid(leaf, ProcessSignal.sigkill);
        }
      }
    }
  }, skip: !Platform.isWindows);

  test(
    'Windows gives a batch file its own path and arguments unchanged',
    () async {
      final echo = File('${root.path}\\arguments.dart');
      await echo.writeAsString(
        "import 'dart:convert';"
        'void main(List<String> a) => print(jsonEncode(a));',
      );
      const arguments = [
        'plain',
        'a&b',
        'c d',
        'p|q',
        'lt<gt>',
        'car^et',
        '(paren)',
        'k=v,w;z',
        'tail\\',
        'sp tail\\',
        'bang!x',
        '',
        '%PATH%',
        '100%',
        'a%b%c',
        '&&echo injected',
        '--dart-define=A=B',
      ];
      // cmd.exe used to run `x\bin\tool.bat` from the working directory for a
      // script under `sdk&x`.
      final decoy = File('${root.path}\\x\\bin\\tool.bat');
      await decoy.create(recursive: true);
      await decoy.writeAsString('@echo off\r\necho decoy> "%~dp0ran"\r\n');
      for (final name in [
        'sdk&x',
        'sdk(1)',
        'a,b;c=d',
        '100%TEMP%^!',
        'with space & more',
      ]) {
        final script = File('${root.path}\\$name\\bin\\tool.bat');
        await script.create(recursive: true);
        await script.writeAsString(
          '@echo off\r\n'
          '"${Platform.resolvedExecutable}" "${echo.path}" %*\r\n'
          'exit /b 7\r\n',
        );
        for (final passed in [arguments, const <String>[]]) {
          final result = await captureResult([
            script.path,
            ...passed,
          ], cwd: root).timeout(const Duration(seconds: 30));
          expect(
            (result.stdout as String).trim(),
            jsonEncode(passed),
            reason: '$name: ${result.stderr}',
          );
          expect(result.exitCode, 7, reason: name);
        }
      }
      expect(File('${root.path}\\x\\bin\\ran').existsSync(), isFalse);
    },
    skip: !Platform.isWindows,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'Windows refuses to give a batch file what cmd.exe cannot quote',
    () async {
      final script = File('${root.path}\\tool.bat');
      await script.writeAsString('@echo off\r\necho started> "%~dp0ran"\r\n');
      for (final argument in ['a"b', 'line\nbreak', 'return\rhere']) {
        await expectLater(
          captureResult([script.path, 'first', argument], cwd: root),
          throwsA(
            isA<ProcessException>().having(
              (error) => error.message,
              'message',
              contains('cmd.exe has no escape'),
            ),
          ),
        );
      }
      expect(File('${root.path}\\ran').existsSync(), isFalse);
      // The same text reaches an executable unchanged, as before.
      final echo = File('${root.path}\\arguments.dart');
      await echo.writeAsString(
        "import 'dart:convert';"
        'void main(List<String> a) => print(jsonEncode(a));',
      );
      final result = await captureResult([
        Platform.resolvedExecutable,
        echo.path,
        'a"b',
        'a&b',
      ], cwd: root);
      expect((result.stdout as String).trim(), jsonEncode(['a"b', 'a&b']));
    },
    skip: !Platform.isWindows,
  );

  test('batch command lines quote only what cmd.exe would act on', () {
    const prompt = r'C:\Windows\System32\cmd.exe';
    String? line(String executable, List<String> arguments) =>
        windowsBatchCommandLine(executable, arguments, commandPrompt: prompt);
    expect(line(r'C:\sdk\bin\dart.exe', ['a&b', '%x%']), isNull);
    expect(
      line(r'C:\flutter sdk\bin\flutter.bat', ['--a=b', 'c d', 'e,f;g']),
      isNull,
      reason: 'Dart already quotes whitespace.',
    );
    expect(
      line(r'C:\a&b\bin\flutter.BAT', ['build', 'c d', '', r'e f\', '--a=b']),
      '"$prompt" /e:ON /v:OFF /s /c '
      r'""C:\a&b\bin\flutter.BAT" build "c d" "" "e f\\" --a=b"',
    );
    expect(
      line(r'C:\sdk\tool.cmd', ['100%', r'tail\', 'x^y']),
      '"$prompt" /e:ON /v:OFF /s /c '
      r'""C:\sdk\tool.cmd" "100%%cd:~,%" tail\ "x^y""',
    );
    expect(
      line(r'C:\50%\tool.cmd', const []),
      '"$prompt" /e:ON /v:OFF /s /c '
      r'""C:\50%%cd:~,%\tool.cmd""',
    );
    for (final name in [r'C:\a,b\t.bat', r'C:\a;b\t.bat', r'C:\a=b\t.bat']) {
      expect(line(name, const []), isNotNull, reason: name);
    }
    expect(
      () => line(r'C:\sdk\tool.bat', ['a"b']),
      throwsA(isA<ProcessException>()),
    );
  }, skip: !Platform.isWindows);

  for (final signal in [ProcessSignal.sigint, ProcessSignal.sigterm]) {
    test(
      '$signal stops a detached build before releasing its output lock',
      () async {
        final source = File('${root.path}/interrupted.dart');
        final childPid = File('${root.path}/child.pid');
        final leafPid = File('${root.path}/leaf.pid');
        final heartbeat = File('${root.path}/heartbeat');
        final imports = jsonEncode(
          File('${repoRoot.path}/tool/lib/build_tools.dart').uri.toString(),
        );
        await source.writeAsString(
          '''
import 'dart:async';
import 'dart:io';
import $imports;
'''
          r'''
Future<void> main(List<String> args) async {
  final root = args[1];
  if (args.first == 'leaf') {
    await File('$root/leaf.pid.next').writeAsString('$pid');
    await File('$root/leaf.pid.next').rename('$root/leaf.pid');
    var count = 0;
    Timer.periodic(const Duration(milliseconds: 20), (_) {
      File('$root/heartbeat').writeAsStringSync('${++count}');
    });
    await Completer<void>().future;
  } else if (args.first == 'child') {
    final leaf = await Process.start(Platform.resolvedExecutable,
        [...Platform.executableArguments, Platform.script.toFilePath(), 'leaf', root]);
    leaf.stdout.drain<void>();
    leaf.stderr.drain<void>();
    await leaf.stdin.close();
    await File('$root/child.pid.next').writeAsString('$pid');
    await File('$root/child.pid.next').rename('$root/child.pid');
    await leaf.exitCode;
  } else {
    final tools = BuildTools(root: Directory(root));
    exitCode = await reportTool(() => tools.locked(() => tools.logged(
      [Platform.resolvedExecutable, ...Platform.executableArguments, Platform.script.toFilePath(), 'child', root],
      File('$root/build.log'),
    )));
  }
}
''',
        );
        final owner = await Process.start(Platform.resolvedExecutable, [
          '--packages=${repoRoot.path}/.dart_tool/package_config.json',
          source.path,
          'owner',
          root.path,
        ], workingDirectory: repoRoot.path);
        final out = owner.stdout.drain<void>();
        final err = owner.stderr.drain<void>();
        int? child, leaf;
        try {
          // The silent build has spawned its own descendant but emitted no log
          // output, so cancellation cannot rely on seeing a first output chunk.
          await waitFor(
            () =>
                childPid.existsSync() &&
                leafPid.existsSync() &&
                heartbeat.existsSync(),
          );
          child = int.parse(await childPid.readAsString());
          leaf = int.parse(await leafPid.readAsString());
          await expectLater(
            BuildTools(root: root).locked(() async {}),
            throwsA(isA<ToolFailure>()),
          );
          expect(owner.kill(signal), isTrue);
          expect(
            await owner.exitCode.timeout(const Duration(seconds: 10)),
            128 + signal.signalNumber,
          );
          await BuildTools(root: root).locked(() async {
            final count = await heartbeat.readAsString();
            await Future<void>.delayed(const Duration(milliseconds: 150));
            expect(
              await heartbeat.readAsString(),
              count,
              reason: 'No old build may write while another owns its lock.',
            );
            expect(await processIsRunning(child!), isFalse);
            expect(await processIsRunning(leaf!), isFalse);
          });
        } finally {
          owner.kill(ProcessSignal.sigkill);
          if (child != null) Process.killPid(child, ProcessSignal.sigkill);
          if (leaf != null) Process.killPid(leaf, ProcessSignal.sigkill);
          await owner.exitCode;
          await Future.wait([out, err]);
        }
      },
      skip: Platform.isWindows,
    );
  }
}
