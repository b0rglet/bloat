// Online status (presence) against a disposable local Tuwunel server: a Bloat
// session that syncs, with Share online status never turned on, must not show
// as online. A plain client marks itself online first, to show the server
// keeps presence at all. Never uses development accounts.
import 'dart:convert';
import 'dart:io';

import 'lib/desktop_acceptance.dart';
import 'lib/matrix_acceptance.dart';
import 'lib/matrix_worker.dart';
import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';

Future<void> main() => toolMain(
  () => withMatrixAcceptance('bloat-presence-', (fixture) async {
    final server = fixture.server;
    final alice = fixture.clients.workers['alice']!;
    final aliceId = '@alice:${server.name}', bobId = '@bob:${server.name}';
    final report = <String, Object?>{};

    // Bob on another, plain client: a sync that says online.
    final login = await matrixRequest(
      server.url,
      '/_matrix/client/v3/login',
      body: {
        'type': 'm.login.password',
        'identifier': {'type': 'm.id.user', 'user': 'bob'},
        'password': fixture.password,
        'initial_device_display_name': 'presence probe',
      },
    ) as Map<String, dynamic>;
    final token = login['access_token'] as String;
    await matrixRequest(
      server.url,
      '/_matrix/client/v3/sync?set_presence=online&timeout=0',
      token: token,
    );
    Future<Map<String, dynamic>> presence(String user) async =>
        await matrixRequest(
          server.url,
          '/_matrix/client/v3/presence/${Uri.encodeComponent(user)}/status',
          token: token,
        ) as Map<String, dynamic>;
    final Map<String, dynamic> online;
    try {
      online = (await eventually<Map<String, dynamic>?>(() async {
        final state = await presence(bobId);
        return state['presence'] == 'online' ? state : null;
      }, description: 'the plain client online'))!;
    } on MatrixHttpException catch (error) {
      report['presence'] = {'unsupported_by_server': '$error'};
      stdout.writeln(const JsonEncoder.withIndent('  ').convert(report));
      return;
    }
    report['plain_client'] = online;

    // Alice's Bloat session has been syncing all along, and keeps syncing.
    report['bloat_sync'] = await alice.call('state');
    await Future<void>.delayed(const Duration(seconds: 2));
    final bloat = await presence(aliceId);
    requireTool(
      bloat['presence'] != 'online' && bloat['currently_active'] != true,
      'A Bloat session that never chose to share showed as $bloat',
    );
    report['bloat_session'] = bloat;
    // Syncs that say offline do not refresh the last-active time either: it
    // keeps growing from the account's sign-in.
    await Future<void>.delayed(const Duration(seconds: 6));
    final later = await presence(aliceId);
    final before = bloat['last_active_ago'], after = later['last_active_ago'];
    requireTool(
      later['presence'] != 'online' &&
          (before is! int || after is! int || after >= before + 5000),
      'A Bloat session refreshed its last-active time: $bloat, then $later',
    );
    report['bloat_session_later'] = later;
    stdout.writeln(const JsonEncoder.withIndent('  ').convert(report));
  }),
);
