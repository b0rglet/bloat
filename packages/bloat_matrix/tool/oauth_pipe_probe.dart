// Private child-process protocol for disposable loopback OAuth tests. The
// parent owns these pipes; session messages must never be copied into logs.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart';

Future<void> main() async {
  if (Platform.environment['BLOAT_OAUTH_PIPE'] != '1') {
    throw StateError('Use the private OAuth test driver.');
  }
  final input = StreamIterator(
    stdin.transform(utf8.decoder).transform(const LineSplitter()),
  );
  Future<Map<String, dynamic>> read() async {
    if (!await input.moveNext()) throw StateError('The parent pipe closed.');
    return jsonDecode(input.current) as Map<String, dynamic>;
  }

  void reply(Map<String, Object?> value) => stdout.writeln(jsonEncode(value));
  ChatSession? session;
  BrowserSignIn? flow;
  try {
    final config = await read();
    final server = Uri.parse(config['server'] as String);
    if (server.scheme != 'http' || server.host != '127.0.0.1') {
      throw StateError('Only the disposable loopback fixture is permitted.');
    }
    if (config['mode'] == 'login') {
      flow = await BrowserSignIn.begin(
        homeserver: server.toString(),
        dataPath: config['path'] as String,
        storeSecret: config['secret'] as String,
        clientId: config['client'] as String,
      );
      reply({'stage': 'authorization', 'url': await flow.authorizationUrl()});
      final callback = await read();
      session = await flow.finish(callbackUrl: callback['callback'] as String);
    } else {
      session = await ChatSession.restore(
        homeserver: server.toString(),
        sessionJson: config['session'] as String,
        dataPath: config['path'] as String,
        storeSecret: config['secret'] as String,
      );
    }
    final before = await session.sessionRecord();
    final frozen = await session.prepareShutdown();
    if (frozen.userId != before.userId || frozen.deviceId != before.deviceId) {
      throw StateError('Shutdown preparation changed the account identity.');
    }
    await session.cancelShutdown();
    final record = await session.sessionRecord();
    reply({
      'stage': 'session',
      'shutdown_barrier': true,
      'user': record.userId,
      'device': record.deviceId,
      'session': record.sessionJson,
    });
    final command = await read();
    if (command['logout'] == true) {
      await session.logout();
      session.dispose();
      session = null;
    }
    reply({'stage': 'done', 'passed': true});
  } catch (error) {
    reply({
      'stage': 'error',
      'category': error is CoreError
          ? error.kind.name
          : error.runtimeType.toString(),
    });
    exitCode = 1;
  } finally {
    await session?.shutdown();
    session?.dispose();
    flow?.dispose();
    await input.cancel();
  }
}
