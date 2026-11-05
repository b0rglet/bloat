import 'dart:io';

import 'package:test/test.dart';

import 'lib/security_probe.dart';
import 'lib/tool_runtime.dart';

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bloat-security-protocol-');
  });
  tearDown(() => root.delete(recursive: true));
  Future<File> script(String source) =>
      File('${root.path}/child.dart').writeAsString(source);

  test('serializes private requests, ignores startup text and bounds diagnostic retention', () async {
    final child = await script(r'''
import 'dart:convert'; import 'dart:io';
Future<void> main() async {
 stdout.writeln('startup text');
 for (var i=0;i<205;i++) {stderr.writeln('$i:${'x'*2100}');}
 await for(final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
  final value=jsonDecode(line) as Map;
  if(value['op']=='quit') {stdout.writeln(jsonEncode({'bloat_test':true,'result':null}));break;}
  stdout.writeln(jsonEncode({'bloat_test':true,'result':value['id']}));
 }
}
''');
    final probe = await SecurityProbe.start(
      command: [Platform.resolvedExecutable, child.path],
    );
    addTearDown(probe.close);
    expect(
      await Future.wait([
        probe.call('first', args: {'id': 'synthetic-private-first'}),
        probe.call('second', args: {'id': 'synthetic-private-second'}),
      ]),
      ['synthetic-private-first', 'synthetic-private-second'],
    );
    final watch = Stopwatch()..start();
    while (probe.errors.length < 200 && watch.elapsedMilliseconds < 5000) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(probe.errors.length, 200);
    expect(probe.errors.first, startsWith('5:'));
    expect(probe.errors.last, startsWith('204:'));
    expect(probe.errors.every((line) => line.length == 2048), isTrue);
    expect(() => probe.errors.clear(), throwsUnsupportedError);
    await probe.close();
    await probe.close();
  });

  test(
    'child failure payloads remain private while expected errors are accepted',
    () async {
      final child = await script(r'''
import 'dart:convert'; import 'dart:io';
Future<void> main() async {
 await for(final line in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
  final op=(jsonDecode(line) as Map)['op'];
  stdout.writeln(jsonEncode({'bloat_test':true,if(op=='quit')'result':null else 'error':'synthetic-private-token'}));
  if(op=='quit') break;
 }
}
''');
      final probe = await SecurityProbe.start(
        command: [Platform.resolvedExecutable, child.path],
      );
      addTearDown(probe.close);
      await expectLater(
        probe.call('login'),
        throwsA(
          isA<ToolFailure>().having(
            (error) => error.message,
            'message',
            allOf(contains('login'), isNot(contains('synthetic-private'))),
          ),
        ),
      );
      expect(await probe.call('login', expectError: true), isNull);
    },
  );

  test('silent child has bounded request and shutdown deadlines', () async {
    final child = await script(r'''
import 'dart:async'; import 'dart:convert'; import 'dart:io';
Future<void> main() async {
 stdin.listen((_){ }); Timer.periodic(const Duration(seconds: 1),(_){});
 stdout.writeln(jsonEncode({'bloat_test':true,'result':'ready'}));
 await Completer<void>().future;
}
''');
    final probe = await SecurityProbe.start(
      command: [Platform.resolvedExecutable, child.path],
    );
    addTearDown(probe.close);
    expect(await probe.call('ready'), 'ready');
    await expectLater(
      probe.call('blocked', timeout: const Duration(milliseconds: 30)),
      throwsA(isA<ToolFailure>()),
    );
    await probe.close(
      timeout: const Duration(milliseconds: 30),
      terminationTimeout: const Duration(seconds: 2),
    );
    expect(await probe.process.exitCode, isNot(0));
  });
}
