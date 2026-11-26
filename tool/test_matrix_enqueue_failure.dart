/// Requires sqlite3 and the disposable Unix Matrix process fixture.
library;

import 'dart:io';

import 'package:test/test.dart';

import 'lib/matrix_case.dart';
import 'lib/matrix_worker.dart';

void main() {
  matrixTests({
    'a failed media insert leaves no runnable upload or orphan dependency': (c) async {
      final database = await _store(c, 'state');
      await c.a('pause_sends', {'paused': true});
      for (final table in [
        'dependent_send_queue_events',
        'send_queue_events',
      ]) {
        await _sql(
          database,
          "CREATE TRIGGER fail_upload BEFORE INSERT ON $table BEGIN SELECT RAISE(ABORT, 'fixture storage unavailable'); END;",
        );
        try {
          await expectLater(
            c.a('attachment', {
              'room': c.room,
              'name': 'test.bin',
              'mime': 'application/octet-stream',
              'bytes': [1, 2, 3],
            }),
            throwsA(workerFailure()),
          );
        } finally {
          await _sql(database, 'DROP TRIGGER fail_upload');
        }
        expect(
          await _sql(database, 'SELECT count(*) FROM send_queue_events'),
          '0',
          reason: table,
        );
        expect(
          await _sql(
            database,
            'SELECT count(*) FROM dependent_send_queue_events',
          ),
          '0',
          reason: table,
        );
      }
      await c.a('pause_sends', {'paused': false});
      await c.a('send', {'room': c.room, 'body': 'Queue remains available'});
      await c.waitMessage(c.bob, 'Queue remains available');
    },
    'a missing local chunk leaves a permanently failed upload': (c) async {
      final media = await _store(c, 'media');
      await c.a('pause_sends', {'paused': true});
      await c.a('attachment_generated_stream', {
        'room': c.room,
        'name': 'missing-chunk.bin',
        'size': 6 * 262144,
      });
      expect(await _sql(media, 'SELECT count(*) FROM media_chunks'), '6');
      expect(
        await _sql(
          media,
          'DELETE FROM media_chunks WHERE offset = 1048576; SELECT changes();',
        ),
        '1',
      );
      await c.a('pause_sends', {'paused': false});
      final state = await _store(c, 'state');
      await eventually(
        () async =>
            await _sql(
              state,
              'SELECT count(*) FROM send_queue_events WHERE wedge_reason IS NOT NULL',
            ) ==
            '1',
      );
      final failed = await eventually(
        () async => (await c.rows(c.alice))
            .where(
              (row) =>
                  row['body'] == 'missing-chunk.bin' &&
                  row['status'] == 'Failed',
            )
            .firstOrNull,
      );
      await c.a('cancel', {
        'room': c.room,
        'transaction': failed!['transaction'],
      });
      await c.a('send', {
        'room': c.room,
        'body': 'Recovered after local read failure',
      });
      await c.waitMessage(c.bob, 'Recovered after local read failure');
    },
  });
}

Future<FileSystemEntity> _store(MatrixCase fixture, String kind) =>
    Directory('${fixture.root.path}/alice')
        .list(recursive: true)
        .singleWhere((file) => file.path.endsWith('/matrix-sdk-$kind.sqlite3'));

Future<String> _sql(FileSystemEntity database, String statement) async {
  final result = await Process.run('sqlite3', [
    '-batch',
    '-cmd',
    '.timeout 5000',
    database.path,
    statement,
  ]);
  if (result.exitCode != 0) {
    throw StateError(
      'Could not set up or inspect the disposable SQLite fixture.',
    );
  }
  return (result.stdout as String).trim();
}
