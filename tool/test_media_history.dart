/// Historical encrypted media/search acceptance through the real public ABI.
library;

import 'dart:io';

import 'lib/tool_runtime.dart';
import 'lib/matrix_probe.dart';
import 'matrix_fixture.dart';
import 'matrix_process_tests.dart';

Future<void> main() => toolMain(
  () => withPeerFixture('bloat-media-history-', (fixture) async {
    final bob = fixture.clients.workers['bob']!, room = fixture.room;
    final payload = List.generate(2 * 1024 * 1024, (i) => i % 251);
    await bob.call(
      'attachment',
      args: {
        'room': room,
        'name': 'old.bin',
        'mime': 'application/octet-stream',
        'bytes': payload,
      },
    );
    final old = await eventually(
      () async => (await bob.call('messages', args: {'room': room}) as List)
          .where(
            (m) => m['attachment']?['name'] == 'old.bin' && m['event'] != null,
          )
          .firstOrNull,
    );
    await bob.call(
      'seed',
      args: {'room': room, 'count': 620},
      timeout: const Duration(seconds: 240),
    );
    await bob.call(
      'attachment',
      args: {
        'room': room,
        'name': 'recent.bin',
        'mime': 'application/octet-stream',
        'bytes': payload.take(1024 * 1024).toList(),
      },
    );
    await eventually(
      () async =>
          (await bob.call('messages', args: {'room': room}) as List).any(
            (m) =>
                m['attachment']?['name'] == 'recent.bin' && m['event'] != null,
          ),
    );
    await runJsonProbe(
      'tool/media_history_probe.dart',
      {
        'server': fixture.server.url,
        'password': fixture.password,
        'path': '${fixture.root.path}/dart',
        'secret': fixtureSecret(32),
        'room': room,
        'old': old['event'],
        'recovery': fixture.clients.recovery['alice'],
      },
      recordKey: 'media_history',
      closeInput: false,
      onRecord: (record, input) async {
        if (record['stage'] == 'watching') {
          await bob.call(
            'send',
            args: {
              'room': room,
              'body': 'Live historyneedle while browsing media',
            },
          );
        } else if (record['stage'] == 'redact_old') {
          await bob.call('open', args: {'room': room, 'event': old['event']});
          final current = await eventually(
            () async =>
                (await bob.call('messages', args: {'room': room}) as List)
                    .where((m) => m['event'] == old['event'])
                    .firstOrNull,
          );
          await bob.call('redact', args: {'room': room, 'row': current['id']});
          await eventually(
            () async =>
                (await bob.call('messages', args: {'room': room}) as List).any(
                  (m) =>
                      m['event'] == old['event'] &&
                      m['kind'] == 'Redacted' &&
                      m['redaction_status'] == null,
                ),
          );
        }
        if (['watching', 'redact_old'].contains(record['stage'])) {
          input.writeln('{}');
          await input.flush();
        }
        if (record['passed'] == true) {
          stdout.writeln(
            'PASS historical encrypted media, byte equality, concurrent live search/context and redaction',
          );
        }
      },
    );
  }),
);
