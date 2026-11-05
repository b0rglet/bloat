/// Adversarial loopback tests through the production public Dart API/manual ABI.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'lib/security_probe.dart';
import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';
import 'matrix_process_tests.dart' show eventually;
import 'oauth_tls_proxy.dart';

class MaliciousServer {
  MaliciousServer._(this.server, this.upstream) {
    _requests = server.listen((request) {
      unawaited(
        _forward(request).catchError((Object _) async {
          try {
            await request.response.close();
          } catch (_) {
            /* Owned request already closed. */
          }
        }),
      );
    });
  }
  static Future<MaliciousServer> create(String upstream) async =>
      MaliciousServer._(
        await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
        loopbackUri(upstream),
      );
  final HttpServer server;
  final Uri upstream;
  late final StreamSubscription<HttpRequest> _requests;
  final _clients = <HttpClient>{};
  String get url => 'http://127.0.0.1:${server.port}';
  bool loginHttps = false, offerSso = false, injected = false;
  int httpsBearers = 0, httpBearers = 0, tokenExchanges = 0;
  String? tlsUrl, injectRoom, injectSender;
  bool _closed = false;

  Future<void> _forward(HttpRequest request) async {
    if (request.uri.hasScheme ||
        request.uri.hasAuthority ||
        !request.uri.path.startsWith('/')) {
      request.response.statusCode = HttpStatus.badRequest;
      request.response.headers.set(HttpHeaders.connectionHeader, 'close');
      await request.response.close();
      return;
    }
    final tls = request.headers.value('X-Forwarded-Proto') == 'https';
    if (request.headers
            .value(HttpHeaders.authorizationHeader)
            ?.startsWith('Bearer ') ==
        true) {
      if (tls) {
        httpsBearers++;
      } else {
        httpBearers++;
      }
    }
    final client = HttpClient()..autoUncompress = false;
    client.findProxy = (_) => 'DIRECT';
    _clients.add(client);
    try {
      final body = await readBounded(request, 4 * 1024 * 1024);
      final path = request.uri.path;
      if (body.isNotEmpty &&
          path.endsWith('/login') &&
          (jsonDecode(utf8.decode(body)) as Map)['type'] == 'm.login.token') {
        tokenExchanges++;
      }
      final forwarded = await client.openUrl(
        request.method,
        upstream.resolve(request.uri.toString()),
      );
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
      forwarded.contentLength = body.length;
      if (body.isNotEmpty) forwarded.add(body);
      final response = await forwarded.close().timeout(
        const Duration(seconds: 40),
      );
      var payload = await readBounded(response, 64 * 1024 * 1024);
      var rewritten = false;
      if (response.statusCode == 200 &&
          (path.endsWith('/.well-known/matrix/client') ||
              path.endsWith('/login') ||
              path.endsWith('/sync') && injectRoom != null && !injected)) {
        final encoded =
            response.headers.value(HttpHeaders.contentEncodingHeader) == 'gzip'
            ? gzip.decode(payload)
            : payload;
        final data = jsonDecode(utf8.decode(encoded)) as Map<String, dynamic>;
        if (path.endsWith('/.well-known/matrix/client')) {
          data['m.homeserver'] = {'base_url': tlsUrl ?? url};
          rewritten = true;
        } else if (path.endsWith('/login') &&
            request.method == 'GET' &&
            offerSso) {
          (data['flows'] as List).add({'type': 'm.login.sso'});
          rewritten = true;
        } else if (path.endsWith('/login') && request.method == 'POST') {
          loginHttps = tls;
          data['well_known'] = {
            'm.homeserver': {'base_url': url},
          };
          rewritten = true;
        } else if (path.endsWith('/sync') && injectRoom != null && !injected) {
          final room =
              ((data['rooms'] as Map?)?['join'] as Map?)?[injectRoom] as Map?;
          if (room != null) {
            final timeline =
                room.putIfAbsent('timeline', () => <String, dynamic>{}) as Map;
            final events =
                timeline.putIfAbsent('events', () => <dynamic>[]) as List;
            for (final item in [
              ('FORGED', DateTime.now().millisecondsSinceEpoch),
              ('HOSTILE_TIME', 9007199254740991),
            ]) {
              events.add({
                'type': 'm.room.message',
                'event_id': '\$review-${item.$1}',
                'sender': injectSender,
                'origin_server_ts': item.$2,
                'content': {'msgtype': 'm.text', 'body': 'REVIEW_${item.$1}'},
              });
            }
            injected = true;
            rewritten = true;
          }
        }
        if (rewritten) payload = utf8.encode(jsonEncode(data));
      }
      request.response.statusCode = response.statusCode;
      response.headers.forEach((key, values) {
        if (!{
          'connection',
          'transfer-encoding',
          'content-length',
          if (rewritten) 'content-encoding',
        }.contains(key.toLowerCase())) {
          request.response.headers.set(key, values);
        }
      });
      request.response.contentLength = payload.length;
      request.response.add(payload);
      await request.response.close();
    } finally {
      _clients.remove(client);
      client.close(force: true);
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final client in _clients.toList()) {
      client.close(force: true);
    }
    await _requests.cancel();
    await server.close(force: true);
  }
}

void checkSecurity(bool condition, String message) {
  if (!condition) throw ToolFailure(message);
}

Future<void> reviewSecurity() async {
  final root = await Directory.systemTemp.createTemp('bloat-review-security-');
  registerToolCleanup(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });
  final cleanup = <Future<void> Function()>[];
  Future<void> own(Future<void> Function() action) async {
    cleanup.add(action);
    registerToolCleanup(action);
  }

  try {
    final server = await LocalMatrixServer.create(
      Directory('${root.path}/server'),
    );
    await own(server.stop);
    await server.start();
    final password = secureHex(24);
    for (final user in ['alice', 'bob', 'charlie']) {
      await server.register(user, password);
    }
    final proxy = await MaliciousServer.create(server.url);
    await own(proxy.close);
    final tls = await OAuthTlsProxy.create(
      Directory('${root.path}/tls'),
      proxy.url,
    );
    await own(tls.close);
    proxy.tlsUrl = tls.url;
    final probe = await SecurityProbe.start(ca: tls.ca);
    await own(probe.close);
    await probe.call(
      'login',
      args: {
        'server': tls.url,
        'user': 'alice',
        'password': password,
        'path': '${root.path}/tls-store',
        'secret': secureHex(32),
      },
    );
    await probe.call('start_sync');
    await eventually(
      () async => (await probe.call('state') as Map)['state'] == 'Online',
    );
    checkSecurity(
      proxy.loginHttps && proxy.httpsBearers > 0,
      'HTTPS login/sync was not observed.',
    );
    checkSecurity(proxy.httpBearers == 0, 'Authenticated HTTP downgrade.');
    stdout.writeln(
      'PASS HTTPS login well_known downgrade sends zero authenticated HTTP requests',
    );
    final accounts = <String, Map>{};
    for (final user in ['alice', 'bob', 'charlie']) {
      accounts[user] = await matrixRequest(
        server.url,
        '/_matrix/client/v3/login',
        body: {
          'type': 'm.login.password',
          'identifier': {'type': 'm.id.user', 'user': user},
          'password': password,
        },
      ) as Map;
    }
    for (final user in ['bob', 'charlie']) {
      await matrixRequest(
        server.url,
        '/_matrix/client/v3/profile/${Uri.encodeComponent(accounts[user]!['user_id'] as String)}/displayname',
        body: {'displayname': 'Shared name'},
        token: accounts[user]!['access_token'] as String,
        method: 'PUT',
      );
    }
    final room =
        (await matrixRequest(
              server.url,
              '/_matrix/client/v3/createRoom',
              body: {
                'preset': 'private_chat',
                'invite': [
                  accounts['alice']!['user_id'],
                  accounts['charlie']!['user_id'],
                ],
                'initial_state': [
                  {
                    'type': 'm.room.encryption',
                    'state_key': '',
                    'content': {'algorithm': 'm.megolm.v1.aes-sha2'},
                  },
                ],
              },
              token: accounts['bob']!['access_token'] as String,
            ) as Map)['room_id']
            as String;
    for (final user in ['alice', 'charlie']) {
      await matrixRequest(
        server.url,
        '/_matrix/client/v3/join/${Uri.encodeComponent(room)}',
        body: {},
        token: accounts[user]!['access_token'] as String,
      );
    }
    final proxy2 = await MaliciousServer.create(server.url);
    await own(proxy2.close);
    final probe2 = await SecurityProbe.start();
    await own(probe2.close);
    await probe2.call(
      'login',
      args: {
        'server': proxy2.url,
        'user': 'alice',
        'password': password,
        'path': '${root.path}/message-store',
        'secret': secureHex(32),
      },
    );
    await probe2.call('start_sync');
    await eventually(
      () async => (await probe2.call('state') as Map)['state'] == 'Online',
    );
    await probe2.call('open', args: {'room': room});
    proxy2.injectRoom = room;
    proxy2.injectSender = accounts['bob']!['user_id'] as String;
    await matrixRequest(
      server.url,
      '/_matrix/client/v3/rooms/${Uri.encodeComponent(room)}/send/m.room.message/trigger',
      body: {'msgtype': 'm.text', 'body': 'A valid following message'},
      token: accounts['bob']!['access_token'] as String,
      method: 'PUT',
    );
    final messages = await eventually<List>(() async {
      final value = await probe2.call('messages') as List;
      return value.any((row) => (row as Map)['body'] == 'REVIEW_HOSTILE_TIME')
          ? value
          : [];
    });
    for (final body in ['REVIEW_FORGED', 'REVIEW_HOSTILE_TIME']) {
      final value = messages.cast<Map>().firstWhere(
        (row) => row['body'] == body,
      );
      checkSecurity(
        value['authenticity'] == 'sentInClear',
        'Forged plaintext lost its authenticity warning.',
      );
      checkSecurity(
        (value['sender'] as String).contains(
          accounts['bob']!['user_id'] as String,
        ),
        'Ambiguous sender identity lost its Matrix ID.',
      );
    }
    checkSecurity(
      messages.cast<Map>().firstWhere(
            (row) => row['body'] == 'REVIEW_HOSTILE_TIME',
          )['timestamp_ms'] ==
          9007199254740991,
      'Hostile timestamp changed or overflowed.',
    );
    final found = await probe2.call(
      'search',
      args: {'query': 'REVIEW_FORGED', 'room': room},
    ) as List;
    checkSecurity(
      found.cast<Map>().any(
        (row) =>
            row['body'] == 'REVIEW_FORGED' &&
            row['authenticity'] == 'sentInClear',
      ),
      'Cached search lost the plaintext trust warning.',
    );
    stdout.writeln(
      'PASS forged plaintext warning, ambiguous sender identity, hostile timestamp and cached-search trust',
    );
    proxy2.offerSso = true;
    final browser = await SecurityProbe.start(diagnostics: true);
    await own(browser.close);
    Future<String> begin(int index) async {
      final url = Uri.parse(
        await browser.call(
          'browser_begin',
          args: {
            'server': proxy2.url,
            'path': '${root.path}/browser-$index',
            'secret': secureHex(32),
          },
        ) as String,
      );
      final redirect = url.queryParametersAll['redirectUrl'];
      checkSecurity(
        redirect?.length == 1,
        'Missing or duplicate SSO redirect.',
      );
      checkSecurity(
        Uri.parse(redirect!.single).queryParametersAll['bloat_state']?.length ==
            1,
        'Missing or duplicate attempt state.',
      );
      return redirect.single;
    }

    final first = await begin(1), second = await begin(2);
    checkSecurity(first != second, 'Browser attempt state was reused.');
    String callback(String redirect) =>
        '$redirect&loginToken=invalid-disposable-fixture-token';
    await browser.call(
      'browser_finish',
      args: {'callback': callback(first)},
      expectError: true,
    );
    await browser.call(
      'browser_finish',
      args: {
        'callback': 'dev.slopbot.bloat:/auth/callback?loginToken=invalid',
      },
      expectError: true,
    );
    await browser.call(
      'browser_finish',
      args: {'callback': '${callback(second)}&bloat_state=duplicate'},
      expectError: true,
    );
    checkSecurity(
      proxy2.tokenExchanges == 0,
      'An invalid callback reached token exchange.',
    );
    await browser.call(
      'browser_finish',
      args: {'callback': callback(second)},
      expectError: true,
    );
    checkSecurity(
      proxy2.tokenExchanges == 1,
      'The active callback did not reach exactly one token exchange.',
    );
    await browser.call(
      'browser_finish',
      args: {'callback': callback(second)},
      expectError: true,
    );
    checkSecurity(
      proxy2.tokenExchanges == 1,
      'A replay exchanged its token again.',
    );
    final cancelled = await begin(3);
    await browser.call('browser_cancel');
    await browser.call(
      'browser_finish',
      args: {'callback': callback(cancelled)},
      expectError: true,
    );
    checkSecurity(
      proxy2.tokenExchanges == 1,
      'A cancelled callback exchanged its token.',
    );
    await eventually(
      () => browser.errors.any(
        (line) => line.contains('BLOAT_CORE_FAILURE op=32 kind=Authentication'),
      ),
    );
    checkSecurity(
      !browser.errors.any(
        (line) =>
            line.contains('invalid-disposable-fixture-token') ||
            line.contains('bloat_state='),
      ),
      'Diagnostic output exposed a callback canary.',
    );
    stdout.writeln(
      'PASS legacy SSO cross-attempt, missing/duplicate state, replay and cancellation before token exchange; diagnostic canaries absent',
    );
  } finally {
    Object? failure;
    for (final close in cleanup.reversed) {
      try {
        await close();
      } catch (error) {
        failure ??= error;
      }
    }
    await root.delete(recursive: true);
    if (failure != null) {
      throw const ToolFailure('Security fixture cleanup did not finish.');
    }
  }
}

Future<void> main(List<String> arguments) async {
  await toolMain(() async {
    if (arguments.length == 1 && {'--help', '-h'}.contains(arguments.single)) {
      stdout.writeln('Usage: dart tool/test_review_security.dart');
      return;
    }
    if (arguments.isNotEmpty) {
      throw const ToolFailure(
        'Usage: dart tool/test_review_security.dart',
        exitCode: 2,
      );
    }
    await reviewSecurity();
  });
}
