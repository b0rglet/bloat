import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'test_review_security.dart';

void main() {
  test('absolute and authority request targets cannot carry a bearer outside the owned origin', () async {
    var upstreamRequests = 0, escapedRequests = 0;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final escaped = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final upstreamListener = upstream.listen((request) async {
      upstreamRequests++;
      request.response.write('owned upstream');
      await request.response.close();
    });
    final escapedListener = escaped.listen((request) async {
      escapedRequests++;
      await request.response.close();
    });
    final proxy = await MaliciousServer.create(
      'http://127.0.0.1:${upstream.port}',
    );
    addTearDown(() async {
      await proxy.close();
      await upstreamListener.cancel();
      await escapedListener.cancel();
      await upstream.close(force: true);
      await escaped.close(force: true);
    });
    Future<String> raw(String target) async {
      final socket = await Socket.connect('127.0.0.1', proxy.server.port);
      try {
        socket.write(
          'GET $target HTTP/1.1\r\nHost: 127.0.0.1:${proxy.server.port}\r\nAuthorization: Bearer synthetic-test-token\r\nConnection: close\r\n\r\n',
        );
        await socket.flush();
        return await utf8.decoder
            .bind(socket)
            .join()
            .timeout(const Duration(seconds: 5));
      } finally {
        socket.destroy();
      }
    }

    for (final target in [
      'http://127.0.0.1:${escaped.port}/private',
      '//127.0.0.1:${escaped.port}/private',
    ]) {
      expect(await raw(target), startsWith('HTTP/1.1 400'));
    }
    expect(upstreamRequests, 0);
    expect(escapedRequests, 0);
    expect(proxy.httpBearers, 0);
    expect(proxy.httpsBearers, 0);
    expect(
      await raw('/owned?next=http://127.0.0.1:${escaped.port}/private'),
      allOf(startsWith('HTTP/1.1 200'), contains('owned upstream')),
    );
    expect(upstreamRequests, 1);
    expect(escapedRequests, 0);
    expect(proxy.httpBearers, 1);
  });
}
