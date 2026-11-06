/// Real encrypted notification routing before the receiving device has keys.
library;

import 'dart:convert';
import 'dart:io';

import 'lib/matrix_probe.dart';
import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';
import 'matrix_process_tests.dart';

void require(bool condition, String message) {
  if (!condition) throw ToolFailure(message);
}

Future<void> main() => toolMain(
  () => withPeerFixture('bloat-notification-relations-', (fixture) async {
    final bob = fixture.clients.workers['bob']!, room = fixture.room;
    Future<String> sentEvent(String body) async => await eventually(
      () async => (await bob.call('messages', args: {'room': room}) as List)
          .where((m) => m['body'] == body && m['event'] != null)
          .map((m) => m['event'] as String)
          .firstOrNull,
    ) as String;

    const rootBody = 'Encrypted notification thread root';
    await bob.call('send', args: {'room': room, 'body': rootBody});
    final root = await sentEvent(rootBody);
    final record = await bob.call('record');
    final session = jsonDecode(record['session'] as String)['session'] as Map;
    // The existing sender's disposable token stays in RAM. These reads inspect
    // the homeserver's actual ciphertext; they do not construct test events.
    Future<void> encryptedEvent(String event, {String? threadRoot}) async {
      final raw = await matrixRequest(
        fixture.server.url,
        '/_matrix/client/v3/rooms/${Uri.encodeComponent(room)}'
        '/event/${Uri.encodeComponent(event)}',
        token: session['access_token'] as String,
      ) as Map;
      final content = raw['content'] as Map;
      require(
        raw['type'] == 'm.room.encrypted' &&
            content['algorithm'] == 'm.megolm.v1.aes-sha2' &&
            content['ciphertext'] is String &&
            (content['ciphertext'] as String).isNotEmpty &&
            !content.containsKey('body'),
        'The SDK did not send an encrypted fixture event.',
      );
      final relation = content['m.relates_to'] as Map?;
      require(
        threadRoot == null
            ? relation == null
            : relation?['rel_type'] == 'm.thread' &&
                  relation?['event_id'] == threadRoot,
        'The encrypted fixture event has unexpected outer relation metadata.',
      );
    }

    await encryptedEvent(root);
    await runJsonProbe(
      'tool/notification_relations_probe.dart',
      {
        'server': fixture.server.url,
        'password': fixture.password,
        'path': '${fixture.root.path}/unsigned-receiver',
        'secret': fixtureSecret(32),
        'room': room,
        'root': root,
      },
      recordKey: 'bloat_notification_relations',
      closeInput: false,
      onRecord: (record, input) async {
        if (record['stage'] != 'watching_without_keys') return;
        const mainBody = 'Encrypted notification main message';
        const threadBody = 'Encrypted notification threaded message';
        await bob.call('send', args: {'room': room, 'body': mainBody});
        final main = await sentEvent(mainBody);
        await bob.call('open', args: {'room': room, 'root': root});
        await bob.call(
          'thread_send',
          args: {'room': room, 'root': root, 'body': threadBody},
        );
        final thread = await sentEvent(threadBody);
        await encryptedEvent(main);
        await encryptedEvent(thread, threadRoot: root);
        await bob.call('open', args: {'room': room});
        input.writeln(jsonEncode({'main': main, 'thread': thread}));
        await input.flush();
      },
    );
    stdout.writeln(
      'PASS real encrypted main/thread notification metadata before decryption',
    );
  }),
);
