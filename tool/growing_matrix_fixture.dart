/// Owned peer/control for the release soak. Secrets stay in private pipes.
library;

import 'dart:convert';
import 'dart:io';

import 'matrix_clients.dart';
import 'matrix_fixture.dart';
import 'lib/matrix_worker.dart';

class GrowingMatrixFixture {
  GrowingMatrixFixture._(this.clients, this.rooms, this.roots);
  static Future<GrowingMatrixFixture> create(
    LocalClients clients,
    List<String> rooms,
    Map<String, String> roots,
  ) async {
    final fixture = GrowingMatrixFixture._(clients, rooms, roots);
    fixture.proxy = await FaultProxy.create(
      clients.server.url,
      controlSecret: fixtureSecret(32),
      setupRoom: fixture.control,
    );
    return fixture;
  }

  final LocalClients clients;
  final List<String> rooms;
  final Map<String, String> roots;
  late final FaultProxy proxy;
  int sequence = 0;
  final counts = <String, int>{'text': 0, 'thread': 0, 'queue_audits': 0};
  Future<Map<String, dynamic>> control(Map<String, dynamic> value) async {
    try {
      return await _control(value);
    } catch (error) {
      const kinds = {
        'network',
        'peer_text',
        'peer_thread',
        'read_marker',
        'audit_queue',
      };
      stdout.writeln(
        'BLOAT_GROWTH_CONTROL_FAILURE ${jsonEncode({'kind': kinds.contains(value['kind']) ? value['kind'] : 'unknown', 'type': error.runtimeType.toString(), 'http_status': error is MatrixHttpException ? error.statusCode : null})}',
      );
      rethrow;
    }
  }

  Future<Map<String, dynamic>> _control(Map<String, dynamic> value) async {
    final operation = value['kind'];
    if (operation == 'network') {
      await proxy.setOnline(value['online'] == true);
      return {'online': proxy.online};
    }
    final room = value['room'] as String?;
    if (room == null || !rooms.contains(room)) {
      throw ArgumentError('Only fixture rooms are permitted.');
    }
    final bob = clients.workers['bob']!;
    if (operation == 'peer_text' || operation == 'peer_thread') {
      sequence++;
      final body = 'Growth $operation ${sequence.toString().padLeft(8, '0')}';
      if (operation == 'peer_thread') {
        await bob.call('open', args: {'room': room, 'root': roots[room]});
        await bob.call(
          'thread_send',
          args: {'room': room, 'root': roots[room], 'body': body},
        );
      } else {
        await bob.call('open', args: {'room': room});
        await bob.call('send', args: {'room': room, 'body': body});
      }
      final row = await eventually(
        () async => (await bob.call('messages', args: {'room': room}) as List)
            .where(
              (m) =>
                  m['event'] != null &&
                  m['status'] == 'Sent' &&
                  m['body'] == body,
            )
            .firstOrNull,
      );
      if (operation == 'peer_thread') {
        await bob.call('open', args: {'room': room});
        counts['thread'] = counts['thread']! + 1;
      } else {
        counts['text'] = counts['text']! + 1;
      }
      return {'event': row['event'], 'body': body};
    }
    if (operation == 'read_marker') {
      final session =
          (jsonDecode(
                (await clients.workers['alice']!.call('record'))['session'],
              ) as Map)['session']
              as Map;
      final path =
          '/_matrix/client/v3/user/${Uri.encodeComponent(session['user_id'] as String)}/rooms/${Uri.encodeComponent(room)}/account_data/m.fully_read';
      try {
        return {
          'event': (await matrixRequest(
            clients.server.url,
            path,
            token: session['access_token'] as String,
          ))['event_id'],
        };
      } on MatrixHttpException catch (error) {
        if (error.statusCode != 404) rethrow;
        return {'event': null};
      }
    }
    if (operation == 'audit_queue') {
      final text = value['text'] as String, name = value['name'] as String;
      if (!text.startsWith('Growth queued ') ||
          !name.startsWith('Growth queued ')) {
        throw ArgumentError('Unexpected queue audit labels.');
      }
      await bob.call('open', args: {'room': room});
      final received = await eventually(() async {
        final rows = await bob.call('messages', args: {'room': room}) as List;
        final texts = rows
            .where((m) => m['body'] == text && m['status'] == 'Sent')
            .toList();
        final files = rows
            .where(
              (m) =>
                  m['body'] == name &&
                  m['attachment'] != null &&
                  m['status'] == 'Sent',
            )
            .toList();
        final drained = rows.any(
          (row) =>
              row['body'] == '$text audit barrier' && row['status'] == 'Sent',
        );
        return drained && texts.isNotEmpty && files.isNotEmpty
            ? (texts, files)
            : null;
      }, timeout: const Duration(seconds: 90));
      final (texts, files) = received!;
      if (texts.length != 1 ||
          files.length != 1 ||
          files[0]['attachment']['encrypted'] != true) {
        throw StateError('Queued deliveries were duplicated or not encrypted.');
      }
      final bytes = await bob.call(
        'download',
        args: {'room': room, 'row': files[0]['id']},
      ) as List;
      if (bytes.length != 262144 ||
          bytes.indexed.any((e) => e.$2 != e.$1 % 251)) {
        throw StateError('The queued encrypted file contents changed.');
      }
      counts['queue_audits'] = counts['queue_audits']! + 1;
      return {'exactly_once': true, 'encrypted_bytes_equal': true};
    }
    throw ArgumentError('Unknown growth fixture operation.');
  }

  Future<void> close() async {
    await proxy.setOnline(true);
    await proxy.close();
  }
}
