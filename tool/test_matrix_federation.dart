/// Two owned loopback TLS Tuwunel homeservers with real encrypted federation.
library;

import 'dart:convert';
import 'dart:io';

import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';
import 'lib/matrix_worker.dart';

Map<String, dynamic> federationConfiguration({
  required int port,
  required String peer,
  required File certificate,
  required File key,
}) {
  if (!RegExp(r'^127\.0\.0\.1:[1-9][0-9]{0,4}$').hasMatch(peer) ||
      Uri.parse('https://$peer').port > 65535) {
    throw const ToolFailure('Federation requires an owned loopback peer.');
  }
  // This upstream setting matches ServerName.host(), which omits the port.
  // The explicit server names still select the two owned TLS listener ports.
  final host = Uri.parse('https://$peer').host;
  return {
    'address': ['127.0.0.1'],
    'port': port,
    'tls': {'certs': certificate.path, 'key': key.path},
    'allow_federation': true,
    'allowed_remote_server_names_experimental': ['^${RegExp.escape(host)}\$'],
    'ip_range_denylist': <String>[],
    'trusted_servers': <String>[],
  };
}

Future<({File ca, File certificate, File key})> federationCertificates(
  Directory root,
) async {
  final ca = File('${root.path}/ca.pem'),
      caKey = File('${root.path}/ca-key.pem');
  final key = File('${root.path}/server-key.pem'),
      csr = File('${root.path}/server.csr'),
      certificate = File('${root.path}/server.pem');
  final caConfig = File('${root.path}/ca.cnf');
  await writePrivate(
    caConfig,
    '[req]\ndistinguished_name=dn\nx509_extensions=ca\n[dn]\n[ca]\nbasicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n',
  );
  await runChecked([
    'openssl',
    'req',
    '-x509',
    '-newkey',
    'rsa:2048',
    '-nodes',
    '-sha256',
    '-days',
    '1',
    '-subj',
    '/CN=Bloat disposable federation CA',
    '-config',
    caConfig.path,
    '-keyout',
    caKey.path,
    '-out',
    ca.path,
  ], quiet: true);
  await runChecked([
    'openssl',
    'req',
    '-new',
    '-newkey',
    'rsa:2048',
    '-nodes',
    '-subj',
    '/CN=127.0.0.1',
    '-keyout',
    key.path,
    '-out',
    csr.path,
  ], quiet: true);
  final extensions = File('${root.path}/server.ext');
  await writePrivate(
    extensions,
    'basicConstraints=critical,CA:FALSE\nsubjectAltName=IP:127.0.0.1\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n',
  );
  await runChecked([
    'openssl',
    'x509',
    '-req',
    '-in',
    csr.path,
    '-CA',
    ca.path,
    '-CAkey',
    caKey.path,
    '-CAcreateserial',
    '-days',
    '1',
    '-sha256',
    '-extfile',
    extensions.path,
    '-out',
    certificate.path,
  ], quiet: true);
  return (ca: ca, certificate: certificate, key: key);
}

void checkFederation(bool condition, String message) {
  if (!condition) throw ToolFailure(message);
}

bool samePayload(List<dynamic> actual, List<int> expected) {
  if (actual.length != expected.length) return false;
  for (var i = 0; i < expected.length; i++) {
    if (actual[i] != expected[i]) return false;
  }
  return true;
}

Future<void> federationErrorCategories(List<LocalMatrixServer> servers) async {
  const categories = [
    'certificate verify failed',
    'certificate_verify_failed',
    'blocked',
    'connection refused',
    'invalid signature',
    'NoKnownServersError',
    'DNSLookupError',
    '401',
    '403',
    '404',
    '502',
    'FederationDeniedError',
    'certificate has expired',
    'no known servers',
    'tls',
  ];
  for (var index = 0; index < servers.length; index++) {
    final file = File('${servers[index].directory.path}/server.log');
    if (!await file.exists()) continue;
    final log = utf8
        .decode(await file.readAsBytes(), allowMalformed: true)
        .toLowerCase();
    final counts = <String, int>{};
    for (final category in categories) {
      final count = RegExp(RegExp.escape(category.toLowerCase()))
          .allMatches(log)
          .length;
      if (count > 0) counts[category] = count;
    }
    stdout.writeln(
      jsonEncode({'federation_server': index, 'error_categories': counts}),
    );
  }
}

Future<Map<String, Object>> matrixFederation({String? executable}) async {
  final root = await Directory.systemTemp.createTemp('bloat-federation-');
  await privateDirectory(root);
  registerToolCleanup(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });
  final servers = <LocalMatrixServer>[], workers = <Worker>[];
  var passed = false;
  try {
    final tls = await federationCertificates(root);
    final firstPort = await freePort();
    var secondPort = await freePort();
    while (secondPort == firstPort) {
      secondPort = await freePort();
    }
    final ports = [firstPort, secondPort];
    final names = ports.map((port) => '127.0.0.1:$port').toList();
    executable ??= await buildWorker();
    for (var index = 0; index < 2; index++) {
      final server = await LocalMatrixServer.create(
        Directory('${root.path}/server-$index'),
        name: names[index],
        extraConfig: federationConfiguration(
          port: ports[index],
          peer: names[1 - index],
          certificate: tls.certificate,
          key: tls.key,
        ),
        processEnvironment: {'BLOAT_FIXTURE_TLS_CA': tls.ca.path},
      );
      servers.add(server);
      registerToolCleanup(server.stop);
      await server.start();
    }
    final password = secureHex(24);
    for (var index = 0; index < 2; index++) {
      final user = index == 0 ? 'alice' : 'bob';
      await servers[index].register(user, password);
      final worker = await Worker.start(executable);
      workers.add(worker);
      registerToolCleanup(worker.close);
      await worker.call(
        'login',
        args: {
          'server': servers[index].url,
          'user': user,
          'password': password,
          'path': '${root.path}/client-$user',
          'secret': secureHex(32),
        },
      );
      await worker.call('start_sync');
      await eventually(
        () async => (await worker.call('state') as Map)['state'] == 'Online',
      );
      await worker.call('bootstrap', args: {'password': password});
    }
    final alice = workers[0], bob = workers[1];
    final room =
        (await alice.call(
              'create_private',
              args: {'name': 'Federated encrypted fixture'},
            ) as Map)['room']
            as String;
    final recipient = '@bob:${names[1]}';
    final via = Uri.encodeComponent(names[0]);
    final permalink = 'https://matrix.to/#/${Uri.encodeComponent(room)}';
    final destination = await bob.call(
      'resolve_link',
      args: {'link': '$permalink?via=$via'},
    ) as Map;
    checkFederation(
      destination['room'] == room && destination['event'] == null,
      'The remote room link did not resolve before joining.',
    );
    await eventually(() async {
      try {
        await alice.call(
          'invite_member',
          args: {'room': room, 'user': recipient},
        );
        return true;
      } on WorkerFailure catch (error) {
        if (error.message.contains('Refresh room permissions')) return false;
        rethrow;
      }
    });
    await eventually(
      () async => ((await bob.call('state') as Map)['invitations'] as List)
          .cast<Map>()
          .any((value) => value['id'] == room),
      timeout: const Duration(seconds: 90),
    );
    await bob.call(
      'join_room',
      args: {'target': '$permalink?via=$via'},
      timeout: const Duration(seconds: 90),
    );
    for (final worker in workers) {
      await eventually(
        () async => ((await worker.call('state') as Map)['rooms'] as List)
            .cast<Map>()
            .any((value) => value['id'] == room),
      );
      await worker.call('open', args: {'room': room});
    }
    final body = 'Federated hello $recipient';
    await alice.call('send', args: {'room': room, 'body': body});
    final received = await eventually<Map?>(
      () async => (await bob.call('messages', args: {'room': room}) as List)
          .cast<Map>()
          .where((value) => value['body'] == body && value['status'] == 'Sent')
          .firstOrNull,
      timeout: const Duration(seconds: 90),
    );
    final mentions =
        (await bob.call(
              'event_mentions',
              args: {'room': room, 'event': received!['event']},
            ) as Map)['user_ids']
            as List;
    final eventLink =
        '$permalink/${Uri.encodeComponent(received['event'] as String)}?via=$via';
    final target =
        await bob.call('resolve_link', args: {'link': eventLink}) as Map;
    checkFederation(
      target['room'] == room && target['event'] == received['event'],
      'The federated event link lost its room or event.',
    );
    await bob.call(
      'open',
      args: {'room': target['room'], 'event': target['event']},
    );
    await eventually(
      () async => (await bob.call('messages', args: {'room': room}) as List)
          .cast<Map>()
          .any(
            (value) =>
                value['event'] == received['event'] && value['body'] == body,
          ),
    );
    await bob.call('open', args: {'room': room});
    checkFederation(
      mentions.length == 1 && mentions.single == recipient,
      'Federated encrypted message lost its exact recipient mention.',
    );
    await bob.call(
      'send',
      args: {'room': room, 'body': 'Federated encrypted reply'},
    );
    await eventually(
      () async => (await alice.call('messages', args: {'room': room}) as List)
          .cast<Map>()
          .any(
            (value) =>
                value['body'] == 'Federated encrypted reply' &&
                value['status'] == 'Sent',
          ),
      timeout: const Duration(seconds: 90),
    );
    final payload = List<int>.generate(256 * 1024, (i) => i % 256);
    await alice.call(
      'attachment',
      args: {
        'room': room,
        'name': 'Federated fixture.bin',
        'mime': 'application/octet-stream',
        'bytes': payload,
      },
    );
    final media = await eventually<Map?>(
      () async => (await bob.call('messages', args: {'room': room}) as List)
          .cast<Map>()
          .where(
            (value) =>
                value['body'] == 'Federated fixture.bin' &&
                value['attachment'] != null,
          )
          .firstOrNull,
      timeout: const Duration(seconds: 90),
    );
    checkFederation(
      (media!['attachment'] as Map)['encrypted'] == true,
      'Federated media was not encrypted.',
    );
    final downloaded = await bob.call(
      'download',
      args: {'room': room, 'row': media['id']},
    ) as List;
    checkFederation(
      samePayload(downloaded, payload),
      'Federated encrypted media bytes differ.',
    );
    checkFederation(
      (await bob.call('messages', args: {'room': room}) as List)
              .cast<Map>()
              .where((value) => value['body'] == body)
              .length ==
          1,
      'Federation duplicated the encrypted message.',
    );
    passed = true;
    return {
      'passed': true,
      'real_tls_federation': true,
      'encrypted_bidirectional_messages': true,
      'exact_mentions': true,
      'routed_room_join_and_event_link': true,
      'encrypted_media_bytes_equal': true,
      'message_exactly_once': true,
    };
  } finally {
    Object? cleanupFailure;
    for (final worker in workers.reversed) {
      try {
        await worker.close();
      } catch (error) {
        cleanupFailure ??= error;
      }
    }
    for (final server in servers.reversed) {
      try {
        await server.stop();
      } catch (error) {
        cleanupFailure ??= error;
      }
    }
    if (!passed) await federationErrorCategories(servers);
    await root.delete(recursive: true);
    if (passed && cleanupFailure != null) {
      throw const ToolFailure('Federation fixture cleanup did not finish.');
    }
  }
}

Future<void> main(List<String> arguments) async {
  await toolMain(() async {
    if (arguments.length == 1 && {'--help', '-h'}.contains(arguments.single)) {
      stdout.writeln('Usage: dart tool/test_matrix_federation.dart');
      return;
    }
    if (arguments.isNotEmpty) {
      throw const ToolFailure(
        'Usage: dart tool/test_matrix_federation.dart',
        exitCode: 2,
      );
    }
    stdout.writeln(jsonEncode(await matrixFederation()));
  });
}
