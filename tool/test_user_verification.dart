/// Two-user SAS and message trust through the hash-verified public Dart ABI.
/// Disposable loopback accounts only; credentials stay in private pipes/RAM.
library;

import 'dart:convert';
import 'dart:io';

import 'lib/matrix_probe.dart';
import 'lib/matrix_worker.dart';
import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';

void requireVerification(bool condition, String description) {
  if (!condition) throw ToolFailure('User verification check: $description.');
}

Future<Map> message(Worker client, String room, String body) async =>
    await eventually(
      () async => (await client.call('messages', args: {'room': room}) as List)
          .where((value) => value['body'] == body && value['event'] != null)
          .firstOrNull,
      description: 'the encrypted verification fixture message',
    ) as Map;

Future<void> stage(Worker client, String expected) async {
  await eventually(
    () async => (await client.call('verification_state'))['stage'] == expected,
    description: 'verification stage $expected',
  );
}

Future<Map> offer(Worker client, String sender, String device) async {
  return await eventually(() async {
    final offers = await client.call('offers') as List;
    if (offers.isEmpty) return null;
    requireVerification(offers.length == 1, 'exactly one incoming offer');
    final value = offers.single as Map;
    requireVerification(
      value['user'] == sender && value['device'] == device,
      'incoming offer bound to the actual requester and device',
    );
    return value;
  }, description: 'a scoped incoming user-verification offer') as Map;
}

Future<void> compare(Worker first, Worker second) async {
  await stage(first, 'compare');
  await stage(second, 'compare');
  final a = await first.call('verification_state');
  final b = await second.call('verification_state');
  requireVerification(
    (a['decimals'] as List).length == 3 &&
        jsonEncode(a['decimals']) == jsonEncode(b['decimals']),
    'both accounts display the same SAS decimals',
  );
}

Future<void> waitForTargetBackup(
  PeerFixture fixture,
  String room,
  String event,
) async {
  final record = await fixture.bob.call('record');
  final token =
      (jsonDecode(record['session'] as String)['session']
              as Map)['access_token']
          as String;
  final target = await matrixRequest(
    fixture.server.url,
    '/_matrix/client/v3/rooms/${Uri.encodeComponent(room)}/event/${Uri.encodeComponent(event)}',
    token: token,
  );
  final backup = await matrixRequest(
    fixture.server.url,
    '/_matrix/client/v3/room_keys/version',
    token: token,
  );
  await eventually(() async {
    try {
      final stored = await matrixRequest(
        fixture.server.url,
        '/_matrix/client/v3/room_keys/keys/${Uri.encodeComponent(room)}/${Uri.encodeComponent(target['content']['session_id'] as String)}?version=${Uri.encodeQueryComponent(backup['version'] as String)}',
        token: token,
      );
      return stored['session_data'] is Map;
    } on MatrixHttpException catch (error) {
      if (error.statusCode != HttpStatus.notFound) rethrow;
      return false;
    }
  }, description: 'the exact session in the disposable recipient backup');
}

Future<void> main() => toolMain(() async {
  await withPeerFixture('bloat-user-verification-', (fixture) async {
    final peers = <Worker>[];
    try {
      final identities = <String, Map>{};
      for (final name in ['alice', 'bob']) {
        final peer = await Worker.startCommand(
          ['dart', 'run', 'tool/features_pipe_probe.dart'],
          directory: Directory('${repoRoot.path}/packages/bloat_matrix'),
          environment: {'BLOAT_FEATURE_PIPE': '1'},
        );
        peers.add(peer);
        identities[name] = await peer.call(
          'login',
          args: {
            'server': fixture.server.url,
            'user': name,
            'password': fixture.password,
            'path': '${fixture.root.path}/public-$name',
            'secret': fixtureSecret(32),
          },
        ) as Map;
        await peer.call('start_sync');
        await eventually(
          () async => (await peer.call('state'))['state'] == 'Online',
        );
        await peer.call(
          'recover',
          args: {'key': fixture.clients.recovery[name]},
        );
        requireVerification(
          (await peer.call('security'))['verified'] == true,
          'the local account is verified before verifying another person',
        );
      }
      final alice = peers[0], bob = peers[1];
      final aliceId = identities['alice']!['user'] as String;
      final bobId = identities['bob']!['user'] as String;
      final change = await fixture.clients.workers['alice']!.call(
        'start_dm',
        args: {'user': bobId},
      );
      final room = change['room']['id'] as String;
      await eventually(
        () async =>
            ((await fixture.bob.call('state'))['invitations'] as List? ??
                    const [])
                .any((value) => value['id'] == room),
      );
      await fixture.bob.call('accept_invite', args: {'room': room});
      for (final peer in peers) {
        await eventually(
          () async => ((await peer.call('state'))['rooms'] as List).any(
            (value) => value['id'] == room,
          ),
        );
        await peer.call('open', args: {'room': room});
      }
      const before = 'Directly delivered before user verification';
      await alice.call('send', args: {'room': room, 'body': before});
      await message(bob, room, before);
      await eventually(
        () async =>
            (await message(bob, room, before))['authenticity'] ==
            'unverifiedIdentity',
        description: 'directly shared key has an unverified identity, not lost provenance',
      );
      stdout.writeln(
        'PASS direct encrypted message distinguishes identity from key provenance',
      );

      await alice.call('request_user_verification', args: {'user': bobId});
      final rejected = await offer(
        bob,
        aliceId,
        identities['alice']!['device'],
      );
      await bob.call('reject_verification', args: {'id': rejected['id']});
      await stage(alice, 'cancelled');
      requireVerification(
        (await message(bob, room, before))['authenticity'] ==
            'unverifiedIdentity',
        'rejecting an offer must not establish trust',
      );
      stdout.writeln(
        'PASS incoming request requires acceptance and rejection leaves trust unchanged',
      );

      await alice.call('request_user_verification', args: {'user': bobId});
      final mismatched = await offer(
        bob,
        aliceId,
        identities['alice']!['device'],
      );
      await bob.call('accept_verification', args: {'id': mismatched['id']});
      await compare(alice, bob);
      await bob.call('cancel_verification', args: {'mismatch': true});
      await stage(alice, 'cancelled');
      await stage(bob, 'cancelled');
      stdout.writeln('PASS mismatched-code cancellation terminates both sides');

      await bob.call('request_user_verification', args: {'user': aliceId});
      final accepted = await offer(alice, bobId, identities['bob']!['device']);
      await alice.call('accept_verification', args: {'id': accepted['id']});
      await compare(alice, bob);
      await alice.call('confirm_verification');
      await bob.call('confirm_verification');
      await stage(alice, 'done');
      await stage(bob, 'done');
      // For other-user flows the native Done gate requires SDK identity trust,
      // rather than merely completing a device-only SAS exchange.
      stdout.writeln(
        'PASS reversed requester, matching SAS, and both SDK user identities verified',
      );

      final old = await message(bob, room, before);
      stdout.writeln(
        'Existing direct-session SDK authenticity after SAS: ${old['authenticity']}',
      );
      const ongoing = 'Message after SAS using the existing sending session';
      await alice.call('send', args: {'room': room, 'body': ongoing});
      final ongoingMessage = await message(bob, room, ongoing);
      requireVerification(
        {
          'unverifiedIdentity',
          'verified',
        }.contains(ongoingMessage['authenticity']),
        'the existing directly delivered session retains its provenance',
      );
      stdout.writeln(
        'New message in existing session after SAS: ${ongoingMessage['authenticity']}',
      );
      // Fresh room means fresh Megolm sessions on both senders. It avoids
      // assuming that later identity trust proves imported/historical keys.
      final freshRoom = await fixture.clients.workers['alice']!.call(
        'create_room',
        args: {'name': 'Verified direct key delivery', 'invite': bobId},
      ) as String;
      await fixture.bob.call('join', args: {'room': freshRoom});
      for (final peer in peers) {
        await eventually(
          () async => ((await peer.call('state'))['rooms'] as List).any(
            (value) => value['id'] == freshRoom,
          ),
        );
        await peer.call('open', args: {'room': freshRoom});
      }
      for (var index = 0; index < peers.length; index++) {
        final body = 'Verified fresh session from peer $index';
        await peers[index].call(
          'send',
          args: {'room': freshRoom, 'body': body},
        );
        final value = await message(peers[1 - index], freshRoom, body);
        requireVerification(
          value['authenticity'] == 'verified',
          'fresh directly delivered session from verified identity',
        );
      }
      stdout.writeln(
        'PASS fresh encrypted sessions from both verified users have no warning',
      );

      final restoredTarget = await message(
        bob,
        freshRoom,
        'Verified fresh session from peer 0',
      );
      await waitForTargetBackup(
        fixture,
        freshRoom,
        restoredTarget['event'] as String,
      );
      // No live source can supply the original key to this new receiver. Its
      // plaintext must come from backup, not from an existing direct session.
      await Future.wait([
        ...peers.map((peer) => peer.close()),
        ...fixture.clients.workers.values.map((peer) => peer.close()),
      ]);
      final restored = await Worker.startCommand(
        ['dart', 'run', 'tool/features_pipe_probe.dart'],
        directory: Directory('${repoRoot.path}/packages/bloat_matrix'),
        environment: {'BLOAT_FEATURE_PIPE': '1'},
      );
      peers.add(restored);
      final restoredIdentity = await restored.call(
        'login',
        args: {
          'server': fixture.server.url,
          'user': 'bob',
          'password': fixture.password,
          'path': '${fixture.root.path}/restored-recipient',
          'secret': fixtureSecret(32),
        },
      );
      requireVerification(
        restoredIdentity['user'] == bobId &&
            restoredIdentity['device'] != identities['bob']!['device'],
        'backup recovery uses a genuinely new recipient device',
      );
      await restored.call('start_sync');
      await eventually(
        () async => (await restored.call('state'))['state'] == 'Online',
      );
      await restored.call(
        'recover',
        args: {'key': fixture.clients.recovery['bob']},
      );
      requireVerification(
        (await restored.call('security'))['verified'] == true,
        'the restored local account is verified',
      );
      await restored.call('open', args: {'room': freshRoom});
      final imported = await message(
        restored,
        freshRoom,
        'Verified fresh session from peer 0',
      );
      requireVerification(
        imported['event'] == restoredTarget['event'] &&
            imported['authenticity'] == 'authenticityNotGuaranteed',
        'backup-only decryption must not invent original-device provenance',
      );
      stdout.writeln(
        'PASS a verified restored account preserves the backup-key provenance warning',
      );
    } finally {
      await Future.wait(peers.reversed.map((peer) => peer.close()));
    }
  });
});
