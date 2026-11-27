/// Shared TLS trust for account requests and encrypted media via the public ABI.
library;

import 'dart:io';

import 'lib/matrix_probe.dart';
import 'lib/native_fixture.dart';
import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';
import 'lib/matrix_worker.dart';
import 'oauth_tls_proxy.dart';

Future<void> checkTlsPeer(
  Uri origin, {
  SecurityContext? context,
  required bool rejected,
}) async {
  SecureSocket? socket;
  try {
    socket = await SecureSocket.connect(
      origin.host,
      origin.port,
      context: context,
      timeout: const Duration(seconds: 5),
    );
    if (rejected) {
      throw const ToolFailure('The negative TLS fixture accepted its peer.');
    }
  } on HandshakeException {
    if (!rejected) {
      throw const ToolFailure('The trusted TLS fixture handshake failed.');
    }
  } on SocketException {
    throw const ToolFailure('The TLS fixture could not reach its local peer.');
  } finally {
    socket?.destroy();
  }
}

Future<void> main() => toolMain(
  () => withPeerFixture('bloat-media-transport-', (fixture) async {
    final tls = await OAuthTlsProxy.create(
      Directory('${fixture.root.path}/tls'),
      fixture.server.url,
    );
    try {
      final addresses = await InternetAddress.lookup('localhost');
      if (!addresses.any((address) => address.address == '127.0.0.1') ||
          addresses.any((address) => !address.isLoopback)) {
        throw const ToolFailure('The TLS fixture requires loopback localhost.');
      }
      final bob = fixture.clients.workers['bob']!, room = fixture.room;
      await bob.call(
        'attachment_generated_stream',
        args: {
          'room': room,
          'name': 'tls-download.bin',
          'mime': 'application/octet-stream',
          'size': 20 * 1024 * 1024 + 13,
        },
      );
      final original = await eventually(
        () async => (await bob.call('messages', args: {'room': room}) as List)
            .where(
              (message) =>
                  message['attachment']?['name'] == 'tls-download.bin' &&
                  message['event'] != null,
            )
            .firstOrNull,
      );
      // Let the original Alice receive the encrypted session before the fresh
      // public-ABI client recovers her backup.
      await eventually(
        () async =>
            (await fixture.clients.workers['alice']!.call(
              'messages',
              args: {'room': room},
            ) as List).any(
              (message) =>
                  message['event'] == original['event'] &&
                  message['attachment']?['encrypted'] == true,
            ),
      );
      final environment = Map<String, String>.of(Platform.environment)
        ..remove('BLOAT_MATRIX_TEST_CA');
      // Keep local fixture traffic independent of ambient proxy settings.
      for (final key in environment.keys.toList()) {
        if ({
          'http_proxy',
          'https_proxy',
          'all_proxy',
        }.contains(key.toLowerCase())) {
          environment.remove(key);
        }
      }
      final compiled = await nativeFixtureCheckout();
      String? uploadedEvent;
      for (final mode in ['untrusted', 'hostname_mismatch', 'transfer']) {
        final server = mode == 'hostname_mismatch'
            ? Uri.parse(tls.url).replace(host: 'localhost').toString()
            : tls.url;
        // Establish that the proxy is serving valid TLS, then require an actual
        // handshake rejection for each negative origin/trust combination.
        // DNS, connection refusal and socket timeouts fail these controls.
        await checkTlsPeer(
          Uri.parse(tls.url),
          context: tls.clientContext,
          rejected: false,
        );
        if (mode != 'transfer') {
          await checkTlsPeer(
            Uri.parse(server),
            context: mode == 'untrusted' ? null : tls.clientContext,
            rejected: true,
          );
        }
        await runJsonProbe(
          'tool/media_transport_probe.dart',
          {
            'mode': mode,
            'server': server,
            'password': fixture.password,
            'path': '${fixture.root.path}/dart-$mode',
            'secret': fixtureSecret(32),
            'room': room,
            'event': original['event'],
            'recovery': fixture.clients.recovery['alice'],
          },
          recordKey: 'media_transport',
          directory: Directory('${compiled.path}/packages/bloat_matrix'),
          environment: {
            ...environment,
            if (mode != 'untrusted') 'BLOAT_MATRIX_TEST_CA': tls.ca.path,
          },
          onRecord: (record, _) {
            if ((record['stage'] as String?)?.startsWith('upload_failed_') ==
                true) {
              stdout.writeln(
                'TLS media response counts: ${tls.mediaResponses}',
              );
            }
            if (record['passed'] == true && mode == 'transfer') {
              uploadedEvent = record['uploaded_event'] as String?;
            }
          },
        );
      }
      if (uploadedEvent == null) {
        throw const ToolFailure('The trusted TLS upload had no remote event.');
      }
      final received = await eventually(
        () async => (await bob.call('messages', args: {'room': room}) as List)
            .where(
              (message) =>
                  message['event'] == uploadedEvent &&
                  message['attachment'] != null,
            )
            .firstOrNull,
      );
      if (received['attachment']['encrypted'] != true ||
          received['body'] != 'TLS **file caption**' ||
          received['attachment']['name'] != 'tls-upload.bin' ||
          received['attachment']['size'] != 20 * 1024 * 1024 + 13) {
        throw const ToolFailure('The TLS upload lost encrypted metadata.');
      }
      final verified = await bob.call(
        'download_check_stream',
        args: {
          'room': room,
          'row': received['id'],
          'size': 20 * 1024 * 1024 + 13,
        },
      ) as Map;
      if (verified['size'] != 20 * 1024 * 1024 + 13 ||
          verified['matches'] != true) {
        throw const ToolFailure(
          'The streamed encrypted TLS upload changed file bytes.',
        );
      }
      stdout.writeln(
        'PASS untrusted CA and wrong hostname rejected; trusted account, '
        'uncached encrypted20MiB download, cancellation and peer-verified streamed upload preserve bytes',
      );
    } finally {
      await tls.close();
    }
  }),
);
