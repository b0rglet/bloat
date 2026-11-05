/// Real public-ABI maintenance/search/edit/redaction behavior on disposable data.
library;

import 'dart:convert';
import 'dart:io';

import 'lib/tool_runtime.dart';
import 'lib/matrix_probe.dart';
import 'matrix_fixture.dart';
import 'matrix_process_tests.dart';

Future<void> main() => toolMain(
  () => withPeerFixture('bloat-maintenance-abi-', (fixture) async {
    final bob = fixture.clients.workers['bob']!, room = fixture.room;
    await bob.call(
      'send',
      args: {'room': room, 'body': 'Search fixture cachedapricot'},
    );
    final target = await eventually(
      () async => (await bob.call('messages', args: {'room': room}) as List)
          .where(
            (m) =>
                m['body'] == 'Search fixture cachedapricot' &&
                m['status'] == 'Sent',
          )
          .firstOrNull,
    );
    await runJsonProbe(
      'tool/maintenance_probe.dart',
      {
        'server': fixture.server.url,
        'password': fixture.password,
        'path': '${fixture.root.path}/dart',
        'secret': fixtureSecret(32),
        'room': room,
        'event': target['event'],
        'recovery': fixture.clients.recovery['alice'],
      },
      recordKey: 'bloat_maintenance',
      timeout: const Duration(seconds: 240),
      onRecord: (record, input) async {
        if (record['stage'] == 'watching') {
          await bob.call(
            'edit',
            args: {
              'room': room,
              'row': target['id'],
              'body': 'Search fixture cachedpear',
            },
          );
        } else if (record['stage'] == 'edited') {
          await bob.call('redact', args: {'room': room, 'row': target['id']});
        }
        if (record['passed'] == true) stdout.writeln(jsonEncode(record));
      },
    );
  }),
);
