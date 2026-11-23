import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';

import 'lib/security_probe.dart';
import 'lib/tool_runtime.dart';
import 'lib/matrix_worker.dart';
import 'lib/javascript_client.dart' show JavaScriptClient;
import 'lib/worker_reply_iterator.dart';

void main() {
  test('cancellation releases a reply stream before the first read', () async {
    final replies = StreamController<int>();
    final reader = WorkerReplyIterator(replies.stream);
    replies.add(1);
    await reader.cancel();
    await replies.close().timeout(const Duration(seconds: 1));
    expect(await reader.moveNext(), isFalse);
  });

  test('cancellation discards a prefetched reply or error', () async {
    for (final sendError in [false, true]) {
      final replies = StreamController<int>();
      final reader = WorkerReplyIterator(replies.stream);
      if (sendError) {
        replies.addError(StateError('early reply error'));
      } else {
        replies.add(42);
      }
      await Future<void>.delayed(Duration.zero);
      await reader.cancel();
      expect(await reader.moveNext(), isFalse);
      await reader.cancel();
      expect(await reader.moveNext(), isFalse);
      await replies.close();
    }
  });

  for (final kind in ['Matrix worker', 'security child', 'JavaScript peer']) {
    group(kind, () {
      late Directory root;
      setUp(
        () async => root = await Directory.systemTemp.createTemp(
          'bloat-pipe-deadline-',
        ),
      );
      tearDown(() => root.delete(recursive: true));
      Future<dynamic> startCommand(List<String> command) async {
        final dynamic client = switch (kind) {
          'security child' => await SecurityProbe.start(command: command),
          'JavaScript peer' => await JavaScriptClient.startCommand(command),
          _ => await Worker.startCommand(command),
        };
        addTearDown(() async {
          client.process.kill(ProcessSignal.sigkill);
          await client.close(
            timeout: const Duration(milliseconds: 100),
            terminationTimeout: const Duration(seconds: 2),
          );
        });
        return client;
      }

      Future<dynamic> start(String source) async {
        final file = await File('${root.path}/child.dart')
            .writeAsString(source);
        return startCommand([Platform.resolvedExecutable, file.path]);
      }

      const silent =
          "import 'dart:async'; void main(){Timer.periodic(const Duration(seconds:1),(_){});}";
      final payload = {
        'bytes': List.generate(2 * 1024 * 1024, (i) => i % 251),
        'private': 'synthetic-private-token',
      };
      Matcher failure(String text) => predicate(
        (Object? e) =>
            (e is WorkerFailure || e is ToolFailure) &&
            e.toString().toLowerCase().contains(text) &&
            !e.toString().contains('synthetic-private-token'),
      );

      test(
        'deadline includes a blocked attachment write and terminates child',
        () async {
          final dynamic client = await start(silent);
          await expectLater(
            (client.call(
              'attachment',
              args: payload,
              timeout: const Duration(milliseconds: 500),
            ) as Future).timeout(const Duration(seconds: 4)),
            throwsA(failure('timed out')),
          );
          expect(
            await (client.process.exitCode as Future<int>).timeout(
              const Duration(seconds: 2),
            ),
            isNot(0),
          );
          await expectLater(
            client.call('later'),
            throwsA(failure('available')),
          );
        },
      );

      test(
        'queued request deadline can terminate a blocked earlier request',
        () async {
          final dynamic client = await start(silent);
          final first = expectLater(
            client.call(
              'attachment',
              args: payload,
              timeout: const Duration(seconds: 10),
            ),
            throwsA(failure('pipe')),
          );
          await expectLater(
            (client.call(
              'queued',
              timeout: const Duration(milliseconds: 300),
            ) as Future).timeout(const Duration(seconds: 4)),
            throwsA(failure('timed out')),
          );
          await first.timeout(const Duration(seconds: 2));
        },
      );

      test('close has its own deadline while a write is blocked', () async {
        final dynamic client = await start(silent);
        final first = expectLater(
          client.call(
            'attachment',
            args: payload,
            timeout: const Duration(seconds: 10),
          ),
          throwsA(anyOf(failure('pipe'), failure('available'))),
        );
        await (client.close(
          timeout: const Duration(milliseconds: 300),
          terminationTimeout: const Duration(seconds: 2),
        ) as Future).timeout(const Duration(seconds: 4));
        await first.timeout(const Duration(seconds: 2));
        await client.close();
        expect(await client.process.exitCode, isNot(0));
      });

      test('close completes before the first reply is requested', () async {
        // --version exits without compiling a script or sending a protocol reply.
        final dynamic client = await startCommand([
          Platform.resolvedExecutable,
          '--version',
        ]);
        expect(
          await (client.process.exitCode as Future<int>).timeout(
            const Duration(seconds: 30),
          ),
          0,
        );
        await (client.close() as Future).timeout(const Duration(seconds: 3));
        await client.close();
      }, timeout: const Timeout(Duration(minutes: 1)));

      test('healthy large requests keep ordering and graceful close', () async {
        final dynamic client = await start(r'''
import 'dart:convert';import 'dart:io';
Future<void> main()async{await for(final line in stdin.transform(utf8.decoder).transform(const LineSplitter())){final a=jsonDecode(line);stdout.writeln(jsonEncode({'bloat_test':true,'id':a['id'],'result':a['bytes']?.length??a['op']}));await stdout.flush();if(a['op']=='quit'||a['op']=='stop')return;}}
''');
        expect(
          await Future.wait<dynamic>([
            client.call('attachment', args: payload),
            client.call('next'),
          ]),
          [2 * 1024 * 1024, 'next'],
        );
        await client.close();
        expect(await client.process.exitCode, 0);
      });
    });
  }
}
