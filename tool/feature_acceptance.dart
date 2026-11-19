/// New feature workflows against disposable Matrix accounts and the public ABI.
library;

import 'dart:convert';
import 'dart:io';

import 'lib/matrix_probe.dart';
import 'lib/matrix_worker.dart';
import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';

Future<void> main(List<String> arguments) => toolMain(() async {
  if (arguments.length > 1 ||
      (arguments.isNotEmpty && arguments.single != '--password-uiaa')) {
    throw const ToolFailure('Usage: feature_acceptance.dart [--password-uiaa]');
  }
  final simulateUiaa = arguments.isNotEmpty;
  await withPeerFixture('bloat-feature-acceptance-', (fixture) async {
    for (final user in ['fresh', 'partial']) {
      await fixture.server.register(user, fixture.password);
    }
    final alice = fixture.clients.workers['alice']!;
    final bob = fixture.clients.workers['bob']!;
    Future<String> token(dynamic worker) async {
      final record = await worker.call('record');
      return (jsonDecode(record['session'] as String)['session']
              as Map)['access_token']
          as String;
    }

    final aliceToken = await token(alice), bobToken = await token(bob);
    final server = fixture.server.url;
    Future<String> create(Map<String, Object?> body) async =>
        (await matrixRequest(
              server,
              '/_matrix/client/v3/createRoom',
              token: aliceToken,
              body: body,
            ) as Map)['room_id']
            as String;
    final publicRoom = await create({
      'name': 'Feature public room',
      'preset': 'public_chat',
      'visibility': 'public',
      'room_alias_name': 'feature-public',
    });
    final powerPath =
        '/_matrix/client/v3/rooms/${Uri.encodeComponent(publicRoom)}/state/m.room.power_levels/';
    const threadNamePolicy = 'moe.crafty.matrix.thread_name';
    final power =
        await matrixRequest(server, powerPath, token: aliceToken) as Map;
    await matrixRequest(
      server,
      powerPath,
      token: aliceToken,
      method: 'PUT',
      body: {...power, threadNamePolicy: 90},
    );
    final space = await create({
      'name': 'Feature Space',
      'preset': 'public_chat',
      'visibility': 'public',
      'creation_content': {'type': 'm.space'},
    });
    await matrixRequest(
      server,
      '/_matrix/client/v3/rooms/${Uri.encodeComponent(space)}'
      '/state/m.space.child/${Uri.encodeComponent(publicRoom)}',
      token: aliceToken,
      method: 'PUT',
      body: {
        'via': [fixture.server.name],
      },
    );
    await matrixRequest(
      server,
      '/_matrix/client/v3/join/${Uri.encodeComponent(publicRoom)}',
      token: bobToken,
      body: <String, Object?>{},
    );
    final reportEvent =
        (await matrixRequest(
              server,
              '/_matrix/client/v3/rooms/${Uri.encodeComponent(publicRoom)}'
              '/send/m.room.message/feature-report',
              token: bobToken,
              method: 'PUT',
              body: {'msgtype': 'm.text', 'body': 'Disposable report target'},
            ) as Map)['event_id']
            as String;
    final highlight =
        (await matrixRequest(
              server,
              '/_matrix/client/v3/rooms/${Uri.encodeComponent(publicRoom)}/send/m.room.message/feature-highlight',
              token: bobToken,
              method: 'PUT',
              body: {
                'msgtype': 'm.text',
                'body': 'Mention from a thread',
                'm.mentions': {
                  'user_ids': ['@alice:${fixture.server.name}'],
                },
                'm.relates_to': {
                  'rel_type': 'm.thread',
                  'event_id': reportEvent,
                  'm.in_reply_to': {'event_id': reportEvent},
                },
              },
            ) as Map)['event_id']
            as String;
    final partialProxy = await FaultProxy.create(server)
      ..rejectSignatureUploads = true;
    final ownerProxy = await FaultProxy.create(server)
      ..servePreviewFixture = true;
    FaultProxy? freshProxy;
    final partialUser = '@partial:${fixture.server.name}';
    Object? publishedMaster;
    Future<Object?> masterKey() async {
      final response = await matrixRequest(
        server,
        '/_matrix/client/v3/keys/query',
        token: aliceToken,
        body: {
          'device_keys': {partialUser: <String>[]},
        },
      ) as Map;
      final identity = (response['master_keys'] as Map?)?[partialUser] as Map?;
      return identity?['keys'];
    }

    try {
      if (simulateUiaa) {
        freshProxy = await FaultProxy.create(server)
          ..requireSigningPassword(
            userId: '@fresh:${fixture.server.name}',
            password: fixture.password,
          );
      }
      await runJsonProbe(
        'tool/feature_probe.dart',
        {
          'server': server,
          'freshServer': freshProxy?.url ?? server,
          'requirePasswordUiaa': simulateUiaa,
          'ownerServer': ownerProxy.url,
          'partialServer': partialProxy.url,
          'password': fixture.password,
          'recovery': fixture.clients.recovery['alice']!,
          'path': '${fixture.root.path}/public-owner',
          'freshPath': '${fixture.root.path}/public-fresh',
          'partialPath': '${fixture.root.path}/public-partial',
          'secret': fixtureSecret(32),
          'freshSecret': fixtureSecret(32),
          'partialSecret': fixtureSecret(32),
          'room': fixture.room,
          'publicRoom': publicRoom,
          'space': space,
          'reportEvent': reportEvent,
          'highlight': highlight,
          'alice': '@alice:${fixture.server.name}',
          'bob': '@bob:${fixture.server.name}',
          'freshUser': '@fresh:${fixture.server.name}',
        },
        recordKey: 'bloat_features',
        closeInput: false,
        timeout: const Duration(minutes: 12),
        onRecord: (record, input) async {
          switch (record['stage']) {
            case 'set_space_avatar':
              final profile = await matrixRequest(
                server,
                '/_matrix/client/v3/profile/${Uri.encodeComponent('@fresh:${fixture.server.name}')}/avatar_url',
                token: aliceToken,
              ) as Map;
              await matrixRequest(
                server,
                '/_matrix/client/v3/rooms/${Uri.encodeComponent(space)}/state/m.room.avatar/',
                token: aliceToken,
                method: 'PUT',
                body: {'url': profile['avatar_url']},
              );
              input.writeln(jsonEncode({'set': true}));
              await input.flush();
            case 'verify_room_notification':
              final rules =
                  (await matrixRequest(
                        server,
                        '/_matrix/client/v3/pushrules/',
                        token: aliceToken,
                      ) as Map)['global']
                      as Map;
              Map? active(String kind) => (rules[kind] as List? ?? const [])
                  .whereType<Map>()
                  .where(
                    (r) => r['rule_id'] == publicRoom && r['enabled'] == true,
                  )
                  .firstOrNull;
              final override = active('override'), roomRule = active('room');
              final value = override != null
                  ? 'mute'
                  : roomRule == null
                  ? 'inherit'
                  : (roomRule['actions'] as List).contains('notify')
                  ? 'all'
                  : 'mentions';
              input.writeln(jsonEncode({'mode': value}));
              await input.flush();
            case 'verify_composed_event':
              final room = Uri.encodeComponent(record['room'] as String);
              final event = Uri.encodeComponent(record['event'] as String);
              final data = await matrixRequest(
                server,
                '/_matrix/client/v3/rooms/$room/event/$event',
                token: aliceToken,
              ) as Map;
              final content = data['content'] as Map;
              final mentions = content['m.mentions'] as Map;
              input.writeln(
                jsonEncode({
                  'verified':
                      content['msgtype'] == 'm.emote' &&
                      (mentions['room'] == true) ==
                          (record['roomMention'] ?? true) &&
                      (mentions['user_ids'] as List).single ==
                          '@fresh:${fixture.server.name}',
                }),
              );
              await input.flush();
            case 'hold_role_sync':
              ownerProxy.holdSyncResponses = true;
              input.writeln(jsonEncode({'held': true}));
              await input.flush();
            case 'release_role_sync':
              final power = await matrixRequest(
                server,
                powerPath,
                token: aliceToken,
              ) as Map;
              final users = power['users'] as Map;
              final preserved =
                  power[threadNamePolicy] == 90 &&
                  users['@bob:${fixture.server.name}'] == 50 &&
                  users['@fresh:${fixture.server.name}'] == 50;
              ownerProxy.holdSyncResponses = false;
              ownerProxy.releaseSync.set();
              input.writeln(jsonEncode({'preserved': preserved}));
              await input.flush();
            case 'resume_partial_setup':
              publishedMaster = await masterKey();
              if (partialProxy.rejectedSignatureUploads == 0 ||
                  publishedMaster == null) {
                throw const ToolFailure(
                  'Partial setup fault was not exercised.',
                );
              }
              partialProxy.rejectSignatureUploads = false;
              input.writeln(jsonEncode({'ready': true}));
              await input.flush();
            case 'partial_setup_identity_preserved':
              final preserved =
                  jsonEncode(await masterKey()) == jsonEncode(publishedMaster);
              input.writeln(jsonEncode({'preserved': preserved}));
              await input.flush();
            case 'formatted_message_delivered':
              await eventually(
                () async =>
                    (await bob.call(
                      'messages',
                      args: {'room': fixture.room},
                    ) as List).any(
                      (message) =>
                          message['body'] == 'Feature **bold** and `code`',
                    ),
                description: 'formatted encrypted message at the peer',
              );
              await bob.call(
                'send',
                args: {
                  'room': fixture.room,
                  'body':
                      'Encrypted highlight for @alice:${fixture.server.name}',
                },
              );
              input.writeln(jsonEncode({'delivered': true}));
              await input.flush();
          }
        },
      );
      if (simulateUiaa) {
        if (freshProxy!.signingChallenges < 3 ||
            freshProxy.rejectedSigningPasswords < 1 ||
            freshProxy.acceptedSigningPasswords < 1) {
          throw const ToolFailure(
            'Simulated password UIAA contract was not exercised.',
          );
        }
        stdout.writeln(
          'PASS simulated password UIAA over real SDK/public ABI: '
          'cancel, reopen, wrong password and authenticated retry '
          '(fixture HTTP contract, not homeserver first-setup policy)',
        );
      }
      stdout.writeln(
        'PASS profile, encryption setup/retry, safety, moderation, '
        'discovery, favourites, room creation and permissions, Spaces, '
        'notification rules, forwarding, typing, mentions, emotes, pins, '
        'link previews, formatted delivery, history and cancellation',
      );
    } finally {
      try {
        await freshProxy?.close();
      } finally {
        try {
          await ownerProxy.close();
        } finally {
          await partialProxy.close();
        }
      }
    }
  });
});
