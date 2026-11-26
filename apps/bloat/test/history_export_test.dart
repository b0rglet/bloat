import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:bloat/core/history_backend.dart';
import 'package:bloat/core/history_export.dart';
import 'package:flutter_test/flutter_test.dart';

HistoryMessage message(String id, String body, [int? seconds]) =>
    HistoryMessage(
      eventId: id,
      senderId: '@alice:test',
      body: body,
      timestamp: seconds == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true),
    );

void main() {
  test('JSON streams complete presentation records and Unicode', () async {
    final output = BytesBuilder();
    final writer = HistoryExportWriter(
      roomId: '!room:test',
      format: HistoryExportFormat.json,
      write: (bytes) async => output.add(bytes),
    );
    await writer.start();
    await writer.add(message('old', 'older\n"quoted" 😀', 10));
    await writer.add(message('new', 'newer', 20));
    await writer.finish();
    final decoded = jsonDecode(utf8.decode(output.takeBytes())) as Map;
    expect(decoded['room_id'], '!room:test');
    expect(decoded['scope'], contains('locally cached decrypted text'));
    final messages = decoded['messages'] as List;
    expect(messages.map((dynamic item) => item['event_id']), ['old', 'new']);
    expect(messages.first['body'], 'older\n"quoted" 😀');
    expect(messages.first['timestamp'], '1970-01-01T00:00:10.000Z');
    expect((messages.first as Map).keys.toSet(), {
      'event_id',
      'sender_id',
      'timestamp',
      'body',
    });
  });

  test('text retains full dates and multiline content', () async {
    final output = BytesBuilder();
    final writer = HistoryExportWriter(
      roomId: '!room:test',
      format: HistoryExportFormat.text,
      write: (bytes) async => output.add(bytes),
    );
    await writer.start();
    await writer.add(message('a', 'line one\rline two\u2028line three', 20));
    await writer.add(message('b', 'unknown'));
    await writer.finish();
    final text = utf8.decode(output.takeBytes());
    expect(
      text,
      contains(
        '[1970-01-01T00:00:20.000Z] @alice:test\n  line one\n  line two\n  line three',
      ),
    );
    expect(text, contains('[Unknown time]'));
    expect(text, contains('Attachments and unavailable history are excluded.'));
  });

  test(
    'exports exceed former message and byte caps with bounded writes',
    () async {
      var total = 0, chunks = 0;
      final writer = HistoryExportWriter(
        roomId: '!room:test',
        format: HistoryExportFormat.json,
        write: (bytes) async {
          expect(
            bytes.length,
            lessThanOrEqualTo(HistoryExportWriter.chunkBytes),
          );
          total += bytes.length;
          chunks++;
        },
      );
      await writer.start();
      for (var i = 0; i < 12000; i++) {
        await writer.add(message('$i', 'full text ' * 120, i));
      }
      await writer.finish();
      expect(writer.messages, 12000);
      expect(total, greaterThan(8 * 1024 * 1024));
      expect(chunks, (total / HistoryExportWriter.chunkBytes).ceil());
      expect(chunks, lessThan(12000));
    },
  );

  test(
    'one large escaped record is written in bounded chunks without loss',
    () async {
      final output = BytesBuilder();
      final writer = HistoryExportWriter(
        roomId: '!room:test',
        format: HistoryExportFormat.json,
        write: (bytes) async {
          expect(
            bytes.length,
            lessThanOrEqualTo(HistoryExportWriter.chunkBytes),
          );
          output.add(bytes);
        },
      );
      final body = '\u0000é😀\n' * 20000;
      await writer.start();
      await writer.add(message('large', body));
      await writer.finish();
      final decoded = jsonDecode(utf8.decode(output.takeBytes())) as Map;
      expect(decoded['messages'][0]['body'], body);
    },
  );

  test('writer awaits destination and propagates write failure', () async {
    final gate = Completer<void>();
    var writes = 0;
    final writer = HistoryExportWriter(
      roomId: '!room:test',
      format: HistoryExportFormat.json,
      write: (bytes) async {
        writes++;
        await gate.future;
      },
    );
    var completed = false;
    await writer.start();
    final pending = writer
        .add(message('large', 'x' * HistoryExportWriter.chunkBytes))
        .then((_) => completed = true);
    await Future<void>.delayed(Duration.zero);
    expect(writes, 1);
    expect(completed, isFalse);
    final failure = expectLater(pending, throwsStateError);
    gate.completeError(StateError('disk full'));
    await failure;
    expect(completed, isFalse);
  });

  test(
    'small records coalesce without mutating retained output chunks',
    () async {
      final chunks = <Uint8List>[];
      final writer = HistoryExportWriter(
        roomId: '!room:test',
        format: HistoryExportFormat.json,
        write: (bytes) async => chunks.add(bytes),
      );
      await writer.start();
      for (var i = 0; i < 2000; i++) {
        await writer.add(message('$i', 'Message $i 😀'));
      }
      await writer.finish();
      final bytes = BytesBuilder();
      for (final chunk in chunks) {
        bytes.add(chunk);
      }
      expect(
        chunks.length,
        (bytes.length / HistoryExportWriter.chunkBytes).ceil(),
      );
      final records =
          (jsonDecode(utf8.decode(bytes.takeBytes())) as Map)['messages']
              as List;
      expect(records, hasLength(2000));
      for (var i = 0; i < records.length; i++) {
        expect(records[i]['event_id'], '$i');
        expect(records[i]['body'], 'Message $i 😀');
      }
    },
  );

  test('finishing waits for the final partial text chunk', () async {
    final gate = Completer<void>();
    var writes = 0;
    final writer = HistoryExportWriter(
      roomId: '!room:test',
      format: HistoryExportFormat.text,
      write: (bytes) async {
        writes++;
        await gate.future;
      },
    );
    await writer.start();
    await writer.add(message('small', 'short message'));
    expect(writes, 0);
    var finished = false;
    final pending = writer.finish().then((_) => finished = true);
    await Future<void>.delayed(Duration.zero);
    expect(writes, 1);
    expect(finished, isFalse);
    gate.complete();
    await pending;
    expect(finished, isTrue);
  });

  test('empty snapshot is valid JSON', () async {
    final output = BytesBuilder();
    final writer = HistoryExportWriter(
      roomId: '!room:test',
      format: HistoryExportFormat.json,
      write: (bytes) async => output.add(bytes),
    );
    await writer.start();
    await writer.finish();
    expect(
      (jsonDecode(utf8.decode(output.takeBytes())) as Map)['messages'],
      isEmpty,
    );
  });
}
