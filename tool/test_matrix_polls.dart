/// Real encrypted polls through the public Dart ABI on disposable accounts.
library;

import 'dart:convert';
import 'dart:io';

import 'lib/matrix_probe.dart';
import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';

Future<void> main() => toolMain(
  () => withPeerFixture('bloat-polls-abi-', (fixture) async {
    final proxy = await FaultProxy.create(
      fixture.server.url,
      controlSecret: fixtureSecret(32),
    );
    try {
      await runJsonProbe(
        'tool/poll_probe.dart',
        {
          'server': proxy.url,
          'peer_server': fixture.server.url,
          'password': fixture.password,
          'path': '${fixture.root.path}/dart',
          'secret': fixtureSecret(32),
          'peer_secret': fixtureSecret(32),
          'room': fixture.room,
          'recovery': fixture.clients.recovery['alice'],
          'peer_recovery': fixture.clients.recovery['bob'],
          'control': proxy.controlSecret,
        },
        recordKey: 'bloat_polls',
        timeout: const Duration(minutes: 8),
        onRecord: (record, _) {
          if (record['passed'] == true) stdout.writeln(jsonEncode(record));
        },
      );
    } finally {
      await proxy.close();
    }
  }),
);
