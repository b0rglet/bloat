/// Compare genuine SDK Sliding Sync with classic sync on the Rust fixture.
library;

import 'package:test/test.dart';

import 'matrix_fixture.dart';
import 'lib/matrix_case.dart';
import 'lib/matrix_worker.dart';

void main() => matrixTests({
  'SyncCompatibilityTests.test_sliding_and_classic_preserve_encrypted_delivery_and_offline_queue':
      (c) async {
        final recovery = await c.a('enable_recovery');
        await c.alice.close();
        c.alice = await c.makeWorker();
        await c.a('login', {
          'server': c.proxy.url,
          'user': 'alice',
          'password': c.password,
          'path': '${c.root.path}/sliding-alice',
          'secret': fixtureSecret(32),
        });
        await c.a('recover', {'key': recovery});
        await c.a('start_sliding_sync', {'room': c.room});
        await eventually(
          () async => (await c.a('cached_rooms') as List).contains(c.room),
        );
        await c.a('open', {'room': c.room});
        expect(await c.a('sliding_state'), 'Running');
        await c.b('send', {
          'room': c.room,
          'body': 'Classic to sliding encrypted message',
        });
        await c.waitMessage(c.alice, 'Classic to sliding encrypted message');
        await c.a('send', {
          'room': c.room,
          'body': 'Sliding to classic encrypted reply',
        });
        await c.waitMessage(c.bob, 'Sliding to classic encrypted reply');
        await c.proxy.setOnline(false);
        await eventually(
          () async => await c.a('sliding_state') == 'Offline',
          timeout: const Duration(seconds: 90),
        );
        await c.a('send', {'room': c.room, 'body': 'Offline sliding queue'});
        await eventually(
          () async => (await c.a('queue', {'room': c.room}) as List).isNotEmpty,
        );
        await c.proxy.setOnline(true);
        await eventually(
          () async => await c.a('sliding_state') == 'Running',
          timeout: const Duration(seconds: 90),
        );
        await c.a('pause_sends', {'paused': false});
        await c.waitMessage(c.bob, 'Offline sliding queue');
        await c.assertOnce(c.bob, 'Offline sliding queue');
        await c.a('stop_sliding_sync');
        await c.a('start_sync');
        await eventually(() async => (await c.a('state'))['state'] == 'Online');
        await c.b('send', {'room': c.room, 'body': 'Classic sync resumed'});
        await c.waitMessage(c.alice, 'Classic sync resumed');
        await c.assertOnce(c.alice, 'Classic sync resumed');
      },
});
