import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'lib/build_tools.dart';
import 'lib/tool_runtime.dart';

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
    if (watch.elapsed > const Duration(seconds: 5)) {
      throw StateError('The disposable child did not reach its test gate.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<bool> running(int pid) async =>
    (await Process.run('/bin/kill', ['-0', '$pid'])).exitCode == 0;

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
        while ((await running(child) || await running(leaf)) &&
            watch.elapsed < const Duration(seconds: 3)) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(await running(child), isFalse);
        expect(await running(leaf), isFalse);
      } finally {
        if (child != null) Process.killPid(child, ProcessSignal.sigkill);
        if (leaf != null) Process.killPid(leaf, ProcessSignal.sigkill);
      }
    },
  );
}
