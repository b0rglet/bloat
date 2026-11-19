/// Disposable loopback TLS forwarding. Does not modify the OS trust store.
library;

import 'dart:async';
import 'dart:io';

import 'matrix_fixture.dart';
import 'lib/media_proxy.dart';
import 'lib/tool_runtime.dart';

class OAuthTlsProxy {
  OAuthTlsProxy._(this.server, this.upstream, this.ca, this.clientContext);
  static Future<OAuthTlsProxy> create(Directory root, String upstream) async {
    final target = loopbackUri(upstream);
    await privateDirectory(root);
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
    Future<void> openssl(List<String> arguments) async {
      final process = await Process.start('openssl', arguments);
      final out = process.stdout.drain<void>(),
          err = process.stderr.drain<void>();
      final code = await process.exitCode.timeout(
        const Duration(seconds: 20),
        onTimeout: () {
          process.kill(ProcessSignal.sigkill);
          return -1;
        },
      );
      await Future.wait([out, err]);
      if (code != 0) {
        throw const ToolFailure(
          'Could not generate the disposable TLS fixture.',
        );
      }
    }

    await openssl([
      'req',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-nodes',
      '-sha256',
      '-days',
      '1',
      '-subj',
      '/CN=Bloat disposable OAuth fixture CA',
      '-config',
      caConfig.path,
      '-keyout',
      caKey.path,
      '-out',
      ca.path,
    ]);
    await openssl([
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
    ]);
    final extensions = File('${root.path}/server.ext');
    await writePrivate(
      extensions,
      'basicConstraints=critical,CA:FALSE\nsubjectAltName=IP:127.0.0.1\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n',
    );
    await openssl([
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
    ]);
    await for (final entry in root.list()) {
      if (entry is File && !Platform.isWindows) {
        PosixTools.instance.chmod(entry.path, 0x180);
      }
    }
    final context = SecurityContext()
      ..useCertificateChain(certificate.path)
      ..usePrivateKey(key.path);
    context.minimumTlsProtocolVersion = TlsProtocolVersion.tls1_2;
    final clientContext = SecurityContext(withTrustedRoots: true)
      ..setTrustedCertificates(ca.path);
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      context,
    );
    final proxy = OAuthTlsProxy._(server, target, ca, clientContext);
    proxy._subscription = server.listen((request) {
      unawaited(
        proxy._forward(request).catchError((Object _) async {
          try {
            await request.response.close();
          } catch (_) {}
        }),
      );
    });
    return proxy;
  }

  final HttpServer server;
  final Uri upstream;
  final File ca;
  final SecurityContext clientContext;
  late final StreamSubscription<HttpRequest> _subscription;
  final _clients = <HttpClient>{};
  final mediaResponses = <String, int>{};
  String get url => 'https://127.0.0.1:${server.port}/';
  Future<void> _forward(HttpRequest request) async {
    // This is an origin server for one owned fixture, never a forward proxy.
    // Absolute/network-path targets could otherwise replace the upstream and
    // receive copied Authorization headers or credential-bearing request bodies.
    final requested = request.uri;
    if (requested.hasScheme ||
        requested.hasAuthority ||
        requested.hasFragment ||
        !requested.path.startsWith('/')) {
      request.response.statusCode = 400;
      await request.response.close();
      return;
    }
    final target = upstream.resolveUri(requested);
    if (target.origin != upstream.origin) {
      request.response.statusCode = 400;
      await request.response.close();
      return;
    }
    final client = HttpClient()..autoUncompress = false;
    client.findProxy = (_) => 'DIRECT';
    _clients.add(client);
    try {
      if (isFixtureMediaPath(target.path)) {
        await forwardFixtureMedia(
          request,
          client,
          target,
          requestHeaders: {'X-Forwarded-Proto': 'https'},
          onResponse: (status) {
            final key = '${request.method} $status';
            mediaResponses.update(key, (count) => count + 1, ifAbsent: () => 1);
          },
        );
        return;
      }
      List<int> body;
      try {
        body = await readBounded(request, 2 * 1024 * 1024);
      } on FormatException {
        request.response.statusCode = 413;
        await request.response.close();
        return;
      }
      final forwarded = await client.openUrl(request.method, target);
      forwarded.followRedirects = false;
      request.headers.forEach((key, values) {
        if (!{
          'connection',
          'transfer-encoding',
          'content-length',
        }.contains(key.toLowerCase())) {
          forwarded.headers.set(key, values);
        }
      });
      forwarded.headers.set('X-Forwarded-Proto', 'https');
      forwarded.contentLength = body.length;
      if (body.isNotEmpty) forwarded.add(body);
      final response = await forwarded.close().timeout(
        const Duration(seconds: 15),
      );
      List<int> payload;
      try {
        payload = await readBounded(response, 2 * 1024 * 1024);
      } on FormatException {
        request.response.statusCode = 502;
        await request.response.close();
        return;
      }
      request.response.statusCode = response.statusCode;
      response.headers.forEach((key, values) {
        if (!{
          'connection',
          'transfer-encoding',
          'content-length',
        }.contains(key.toLowerCase())) {
          request.response.headers.set(key, values);
        }
      });
      request.response.contentLength = payload.length;
      if (request.method != 'HEAD') request.response.add(payload);
      await request.response.close();
    } finally {
      _clients.remove(client);
      client.close(force: true);
    }
  }

  Future<void> close() async {
    for (final client in _clients.toList()) {
      client.close(force: true);
    }
    await server.close(force: true);
    await _subscription.cancel();
  }
}
