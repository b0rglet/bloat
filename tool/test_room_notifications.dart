/// Synced room mute settings through the public ABI and a real homeserver.
library;

import 'dart:convert';
import 'dart:io';

import 'lib/matrix_probe.dart';
import 'lib/matrix_worker.dart';
import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';

Future<void> main() => toolMain(
  () => withPeerFixture('bloat-room-notifications-', (fixture) async {
    final bob = fixture.clients.workers['bob']!, room = fixture.room;
    final record = await bob.call('record');
    final session = jsonDecode(record['session'] as String)['session'] as Map;
    var pushRuleRequests = 0, beforeOfflineMute = 0;
    final proxy = await FaultProxy.create(
      fixture.server.url,
      onRequest: (category) {
        if (category == 'push_rules') pushRuleRequests++;
      },
    );
    const queuedBody = 'Message enqueued during pending room mute';
    Future<String> received(String body) async => await eventually(
      () async => (await bob.call('messages', args: {'room': room}) as List)
          .where((message) => message['body'] == body)
          .map((message) => message['event'] as String?)
          .whereType<String>()
          .firstOrNull,
    ) as String;
    try {
      await runJsonProbe(
        'tool/room_notifications_probe.dart',
        {
          'server': proxy.url,
          'observerServer': fixture.server.url,
          'password': fixture.password,
          'recovery': fixture.clients.recovery['alice']!,
          'path': '${fixture.root.path}/public-owner',
          'observerPath': '${fixture.root.path}/public-observer',
          'secret': fixtureSecret(32),
          'observerSecret': fixtureSecret(32),
          'room': room,
          'queuedBody': queuedBody,
        },
        recordKey: 'bloat_room_notifications',
        closeInput: false,
        timeout: const Duration(minutes: 6),
        onRecord: (record, input) async {
          final stage = record['stage'];
          if (stage == 'disconnect_owner' || stage == 'reconnect_owner') {
            final online = stage == 'reconnect_owner';
            if (!online) beforeOfflineMute = pushRuleRequests;
            // Request observation precedes this delay. The two-second send
            // deadline therefore expires before the mute response can arrive.
            proxy.latencySeconds = online ? 0 : 3;
            await proxy.setOnline(online);
            input.writeln(jsonEncode({'online': online}));
            await input.flush();
            return;
          }
          if (stage == 'pending_mute_request') {
            await eventually(
              () => pushRuleRequests > beforeOfflineMute,
              timeout: const Duration(seconds: 10),
              description: 'the pending room notification request',
            );
            input.writeln(jsonEncode({'requestSeen': true}));
            await input.flush();
            return;
          }
          if (stage == 'queued_owner_delivery') {
            await received(queuedBody);
            input.writeln(jsonEncode({'delivered': true}));
            await input.flush();
            return;
          }
          if (!{
            'baseline_message',
            'muted_message',
            'remote_unmuted_message',
            'restored_muted_message',
            'restored_unmuted_message',
          }.contains(stage)) {
            return;
          }
          // Explicit mentions exercise suppression even when account defaults
          // notify only for mentions. Content is sent by the real SDK.
          final body = '$stage @alice:${fixture.server.name}';
          await bob.call('send', args: {'room': room, 'body': body});
          final event = await received(body);
          final raw = await matrixRequest(
            fixture.server.url,
            '/_matrix/client/v3/rooms/${Uri.encodeComponent(room)}'
            '/event/${Uri.encodeComponent(event)}',
            token: session['access_token'] as String,
          ) as Map;
          final content = raw['content'] as Map;
          if (raw['type'] != 'm.room.encrypted' ||
              content['algorithm'] != 'm.megolm.v1.aes-sha2' ||
              content['ciphertext'] is! String ||
              (content['ciphertext'] as String).isEmpty ||
              content.containsKey('body')) {
            throw const ToolFailure(
              'Room notification fixture was not encrypted.',
            );
          }
          input.writeln(jsonEncode({'event': event, 'body': body}));
          await input.flush();
        },
      );
      stdout.writeln(
        'PASS synced room mute/unmute, encrypted muted delivery, restored settings, notification resumption and offline retry',
      );
    } finally {
      await proxy.close();
    }
  }),
);
