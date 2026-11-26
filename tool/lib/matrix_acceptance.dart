import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../matrix_fixture.dart';
import '../matrix_clients.dart';
import 'desktop_acceptance.dart';

class MatrixAcceptance {
  MatrixAcceptance(this.root, this.server, this.clients, this.password);
  final String root, password;
  final LocalMatrixServer server;
  final LocalClients clients;
  Map<String, String> environment([Map<String, String> extra = const {}]) =>
      desktopEnvironment({
        'BLOAT_TEST_SERVER': server.url,
        'BLOAT_TEST_PASSWORD': password,
        'BLOAT_TEST_ALICE_RECOVERY': clients.recovery['alice']!,
        'BLOAT_TEST_RUN': randomHex(8),
        'BLOAT_TEST_LAUNCH_SCOPE': sha256
            .convert(
              utf8.encode(Directory(rootPath).resolveSymbolicLinksSync()),
            )
            .toString(),
        'BLOAT_TEST_ROOM': clients.room,
        ...extra,
      });
}

Future<T> withMatrixAcceptance<T>(
  String prefix,
  Future<T> Function(MatrixAcceptance) action,
) => withTemporaryDirectory(prefix, (root) async {
  final server = await LocalMatrixServer.create(Directory('$root/server'));
  try {
    await server.start();
    final password = randomHex(24);
    for (final user in ['alice', 'bob']) {
      await server.register(user, password);
    }
    final clients = await LocalClients.create(
      server,
      Directory('$root/clients'),
      {'alice': password, 'bob': password},
    );
    try {
      return await action(MatrixAcceptance(root, server, clients, password));
    } finally {
      await clients.close();
    }
  } finally {
    await server.stop();
  }
});

class SerialOperations {
  Future<void> _tail = Future<void>.value();
  Future<T> run<T>(Future<T> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }
}
