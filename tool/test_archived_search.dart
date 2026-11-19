/// Sign out two real devices, stop the homeserver, then search in a fresh process.
library;

import 'dart:convert';
import 'dart:io';

import 'lib/matrix_probe.dart';
import 'lib/tool_runtime.dart';
import 'matrix_clients.dart';
import 'lib/matrix_worker.dart';

class _Credentials implements FixtureCredentialStore {
  final records = <(String, String), String>{};
  @override
  Future<String?> getPassword(String service, String account) async =>
      records[(service, account)];
  @override
  Future<void> setPassword(String service, String account, String value) async {
    records[(service, account)] = value;
  }
}

Future<void> main() => toolMain(() async {
  final credentials = _Credentials();
  await withPeerFixture('bloat-archived-search-', (fixture) async {
    final accounts = <Map<String, Object?>>[];
    const needle = 'Local encrypted development room ready.';
    const original = 'Superseded text before an edit.';
    const removed = 'Formerly indexed text before redaction.';
    const neighbor = 'Retained main timeline neighbor.';
    const reply = 'Retained encrypted thread reply.';
    final alice = fixture.clients.workers['alice']!;
    Future<String> eventFor(String name, String body) async {
      final worker = fixture.clients.workers[name]!;
      return await eventually(() async {
        final page = await worker.call(
          'search_cache',
          args: {'query': body, 'room': fixture.room},
        );
        final hits = page['results'] as List;
        return hits.length == 1 ? hits.single['event'] as String : null;
      }) as String;
    }

    final target = await eventFor('alice', needle);
    Future<String> sendRetained(String body) async {
      await alice.call('send', args: {'room': fixture.room, 'body': body});
      await eventFor('bob', body);
      return await eventually(
        () async =>
            (await alice.call('messages', args: {'room': fixture.room}) as List)
                .where((m) => m['body'] == body && m['status'] == 'Sent')
                .map((m) => m['id'] as String)
                .firstOrNull,
      ) as String;
    }

    final editRow = await sendRetained(original);
    await alice.call(
      'edit',
      args: {'room': fixture.room, 'row': editRow, 'body': neighbor},
    );
    await eventFor('alice', neighbor);
    final removedRow = await sendRetained(removed);
    await alice.call('redact', args: {'room': fixture.room, 'row': removedRow});
    for (final worker in fixture.clients.workers.values) {
      await eventually(() async {
        final page = await worker.call(
          'search_cache',
          args: {'query': removed, 'room': fixture.room},
        );
        return (page['results'] as List).isEmpty ? true : null;
      });
    }
    await alice.call('open', args: {'room': fixture.room, 'root': target});
    await alice.call(
      'thread_send',
      args: {'room': fixture.room, 'root': target, 'body': reply},
    );
    final threadEvent = await eventFor('alice', reply);
    for (final name in ['alice', 'bob']) {
      final worker = fixture.clients.workers[name]!;
      if (await eventFor(name, needle) != target ||
          await eventFor(name, reply) != threadEvent) {
        throw const ToolFailure('Both devices must retain the same events.');
      }
      await eventFor(name, neighbor);
      final info = await worker.call('record');
      final keys = jsonDecode(
        (await credentials.getPassword(LocalClients.service, '$name.sdk'))!,
      ) as Map;
      accounts.add({
        'user': info['user'],
        'device': info['device'],
        'session': info['session'],
        'key': keys['secret'],
        'path': '${fixture.clients.directory.path}/$name',
      });
    }
    await fixture.clients.close();
    final configuration = {
      'accounts': accounts,
      'room': fixture.room,
      'event': target,
      'query': needle,
      'neighbor': neighbor,
      'obsolete': [original, removed],
      'threadQuery': reply,
      'threadEvent': threadEvent,
    };
    await runJsonProbe('tool/archive_probe.dart', {
      ...configuration,
      'server': fixture.server.url,
    }, recordKey: 'archiveProbe');
    for (final account in accounts) {
      account.remove('session');
    }
    credentials.records.clear();
    await fixture.server.stop();
    await runJsonProbe(
      'tool/archive_probe.dart',
      configuration,
      recordKey: 'archiveProbe',
    );
    stdout.writeln(
      'PASS offline restart, two archived devices, exact encrypted event and thread, edited neighbors and redactions',
    );
  }, credentials: credentials);
});
