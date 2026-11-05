import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'lib/tool_runtime.dart';
import 'test_matrix_federation.dart';

void main() {
  test(
    'federation configuration uses the upstream host-only loopback allowlist',
    () {
      final config = federationConfiguration(
        port: 18448,
        peer: '127.0.0.1:18449',
        certificate: File('/fixture/cert.pem'),
        key: File('/fixture/key.pem'),
      );
      expect(config['address'], ['127.0.0.1']);
      expect(config['allow_federation'], isTrue);
      expect(config['trusted_servers'], isEmpty);
      final patterns =
          config['allowed_remote_server_names_experimental'] as List;
      expect(patterns, hasLength(1));
      final peer = RegExp(patterns.single as String);
      expect(peer.hasMatch('127.0.0.1'), isTrue);
      for (final value in [
        '127X0X0X1',
        '127.0.0.10',
        'x127.0.0.1',
        '127.0.0.1.example',
        'example.org',
      ]) {
        expect(peer.hasMatch(value), isFalse, reason: value);
      }
      for (final invalid in [
        'example.org:18449',
        '127.0.0.1',
        '127.0.0.1:0',
        '127.0.0.1:65536',
        '127.0.0.1:18449/other',
      ]) {
        expect(
          () => federationConfiguration(
            port: 18448,
            peer: invalid,
            certificate: File('/fixture/cert.pem'),
            key: File('/fixture/key.pem'),
          ),
          throwsA(isA<ToolFailure>()),
          reason: invalid,
        );
      }
    },
  );

  test(
    'disposable CA accepts its signed IP leaf while default trust rejects it',
    () async {
      ensurePrivateUmask();
      final root = await Directory.systemTemp.createTemp('bloat-fed-cert-');
      addTearDown(() => root.delete(recursive: true));
      final certificates = await federationCertificates(root);
      final serverContext = SecurityContext()
        ..useCertificateChain(certificates.certificate.path)
        ..usePrivateKey(certificates.key.path);
      final server = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        serverContext,
      );
      // Failed handshakes are deliberately expected for the untrusted client.
      final requests = server.listen((request) async {
        request.response.write('owned TLS fixture');
        await request.response.close();
      }, onError: (Object _) {});
      addTearDown(() async {
        await requests.cancel();
        await server.close(force: true);
      });
      final uri = Uri.parse('https://127.0.0.1:${server.port}');
      Future<String> request(SecurityContext context) async {
        final client = HttpClient(context: context)
          ..findProxy = (_) => 'DIRECT';
        try {
          final response = await (await client.getUrl(uri))
              .close()
              .timeout(const Duration(seconds: 5));
          return utf8.decode(await response.expand((bytes) => bytes).toList());
        } finally {
          client.close(force: true);
        }
      }

      await expectLater(
        request(SecurityContext(withTrustedRoots: false)),
        throwsA(isA<HandshakeException>()),
      );
      final trusted = SecurityContext(withTrustedRoots: false)
        ..setTrustedCertificates(certificates.ca.path);
      expect(await request(trusted), 'owned TLS fixture');
    },
  );
}
