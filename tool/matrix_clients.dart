/// Trusted disposable peers. Account secrets remain in RAM or the OS vault.
library;

import 'dart:convert';
import 'dart:io';

import 'matrix_fixture.dart';
import 'matrix_process_tests.dart';

abstract interface class FixtureCredentialStore {
  Future<String?> getPassword(String service, String account);
  Future<void> setPassword(String service, String account, String value);
}

class LocalClients {
  LocalClients._(
    this.server,
    this.directory,
    this.passwords,
    this.keychain,
    this.credentialService,
  );
  static Future<LocalClients> create(
    LocalMatrixServer server,
    Directory directory,
    Map<String, String> passwords, {
    FixtureCredentialStore? keychain,
    String credentialService = service,
  }) async {
    final clients = LocalClients._(
      server,
      directory,
      passwords,
      keychain,
      credentialService,
    );
    await fixturePrivateDirectory(directory);
    try {
      await clients._start();
      return clients;
    } catch (_) {
      await clients.close();
      rethrow;
    }
  }

  final LocalMatrixServer server;
  final Directory directory;
  final Map<String, String> passwords;
  final FixtureCredentialStore? keychain;
  final String credentialService;
  final workers = <String, Worker>{};
  final recovery = <String, String>{};
  late final String room;
  static const service = 'dev.slopbot.bloat.local-matrix';

  Future<void> _start() async {
    final executable = await buildWorker();
    for (final entry in passwords.entries) {
      final savedText = await keychain?.getPassword(
        credentialService,
        '${entry.key}.sdk',
      );
      final saved = savedText == null ? null : jsonDecode(savedText) as Map;
      final secret = saved?['secret'] as String? ?? fixtureSecret(32);
      final worker = await Worker.start(executable);
      workers[entry.key] = worker;
      final args = <String, dynamic>{
        'server': server.url,
        'path': '${directory.path}/${entry.key}',
        'secret': secret,
      };
      final record = saved != null
          ? await worker.call(
              'restore',
              args: {...args, 'session': saved['session']},
            )
          : await worker.call(
              'login',
              args: {...args, 'user': entry.key, 'password': entry.value},
            );
      await keychain?.setPassword(
        credentialService,
        '${entry.key}.sdk',
        jsonEncode({'session': record['session'], 'secret': secret}),
      );
      await worker.call('start_sync');
      await eventually(
        () async => (await worker.call('state'))['state'] == 'Online',
      );
      await worker.call('bootstrap', args: {'password': entry.value});
      final status = await eventually(() async {
        final status = await worker.call('security');
        return status['verified'] == true && status['recovery'] != 'unknown'
            ? status
            : null;
      });
      var key = await keychain?.getPassword(
        credentialService,
        '${entry.key}.recovery',
      );
      if (status['recovery'] == 'disabled') {
        key = await worker.call('enable_recovery') as String;
        await keychain?.setPassword(
          credentialService,
          '${entry.key}.recovery',
          key,
        );
      }
      if (key == null) {
        throw StateError(
          'The local account recovery key is not available in its OS vault.',
        );
      }
      recovery[entry.key] = key;
    }
    final marker = File('${directory.path}/room.json');
    final created = !await marker.exists();
    if (!created) {
      room = (jsonDecode(await marker.readAsString()) as Map)['room'] as String;
    } else {
      room = await workers['alice']!.call(
        'create_room',
        args: {
          'name': 'Bloat local development',
          'invite': '@bob:${server.name}',
        },
      ) as String;
      await workers['bob']!.call('join', args: {'room': room});
      await fixturePrivateFile(marker, jsonEncode({'room': room}));
    }
    for (final worker in workers.values) {
      await eventually(
        () async => ((await worker.call('state'))['rooms'] as List? ?? []).any(
          (r) => r['id'] == room,
        ),
      );
      await worker.call('open', args: {'room': room});
    }
    if (created) {
      await workers['alice']!.call(
        'send',
        args: {'room': room, 'body': 'Local encrypted development room ready.'},
      );
      await eventually(
        () async =>
            (await workers['bob']!.call(
              'messages',
              args: {'room': room},
            ) as List).any(
              (m) => m['body'] == 'Local encrypted development room ready.',
            ),
      );
    }
  }

  Future<void> close() async {
    Object? first;
    for (final worker in workers.values) {
      try {
        await worker.close();
      } catch (error) {
        first ??= error;
      }
    }
    if (first != null) {
      throw StateError(
        'A trusted local fixture client could not finish closing.',
      );
    }
  }
}
