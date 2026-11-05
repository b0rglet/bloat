// Private synthetic OAuth issuer over a real loopback Matrix homeserver.
// Tokens stay in RAM; the actual SDK performs refresh and session serialization.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../matrix_fixture.dart';
import 'tool_runtime.dart';

class QuitAuthFixture {
  QuitAuthFixture._(this.upstream, this.server) {
    _subscription = server.listen((request) {
      unawaited(
        _handle(request).catchError((Object _) async {
          try {
            request.response.statusCode = 502;
            await request.response.close();
          } catch (_) {}
        }),
      );
    });
  }
  static Future<QuitAuthFixture> create(String upstream) async =>
      QuitAuthFixture._(
        loopbackUri(upstream),
        await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      );
  final Uri upstream;
  final HttpServer server;
  late final StreamSubscription<HttpRequest> _subscription;
  final _clients = <HttpClient>{};
  final tokenRequested = Completer<void>(), releaseToken = Completer<void>();
  final rotatedAccess = secureHex(32), rotatedRefresh = secureHex(32);
  String? _upstreamAccess;
  bool armed = false, holdToken = false;
  int refreshCalls = 0;
  String get url => 'http://127.0.0.1:${server.port}';

  // Convert only this fixture's saved account; the real encrypted SDK store
  // retains the same user/device identity. No production authentication changes.
  String oauthAccount(String encoded) {
    final account = jsonDecode(encoded) as Map<String, dynamic>;
    final saved = jsonDecode(account['sessionJson'] as String) as Map;
    final session = (saved['session'] ?? saved) as Map;
    _upstreamAccess = session['access_token'] as String;
    account['sessionJson'] = jsonEncode({
      'kind': 'OAuth',
      'session': {
        'client_id': 'quit-refresh-fixture',
        'user': {
          'user_id': account['userId'],
          'device_id': account['deviceId'],
          'access_token': _upstreamAccess,
          'refresh_token': secureHex(32),
        },
      },
    });
    return jsonEncode(account);
  }

  bool savedRotation(String encoded) {
    final account = jsonDecode(encoded) as Map;
    final saved = jsonDecode(account['sessionJson'] as String) as Map;
    return saved['session']?['user']?['refresh_token'] == rotatedRefresh;
  }

  Future<void> _json(HttpRequest request, int code, Object data) async {
    request.response.statusCode = code;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(data));
    await request.response.close();
  }

  Future<void> _handle(HttpRequest request) async {
    final path = request.uri.path;
    if (path.endsWith('/auth_metadata') && _upstreamAccess != null) {
      await _json(request, 200, {
        'issuer': '$url/',
        'authorization_endpoint': '$url/authorize',
        'token_endpoint': '$url/token',
        'jwks_uri': '$url/jwks',
        'revocation_endpoint': '$url/revoke',
        'account_management_uri': '$url/account',
        'response_types_supported': ['code'],
        'grant_types_supported': ['authorization_code', 'refresh_token'],
        'code_challenge_methods_supported': ['S256'],
        'token_endpoint_auth_methods_supported': ['none'],
        'scopes_supported': [
          'openid',
          'urn:matrix:client:api:*',
          'urn:matrix:client:device:*',
        ],
      });
      return;
    }
    if (path == '/token') {
      await readBounded(request, 16384);
      refreshCalls++;
      if (!tokenRequested.isCompleted) tokenRequested.complete();
      if (holdToken) await releaseToken.future;
      await _json(request, 200, {
        'access_token': rotatedAccess,
        'refresh_token': rotatedRefresh,
        'token_type': 'Bearer',
        'expires_in': 3600,
      });
      return;
    }
    final authorization = request.headers.value(
      HttpHeaders.authorizationHeader,
    );
    if (armed && authorization == 'Bearer $_upstreamAccess') {
      await _json(request, 401, {
        'errcode': 'M_UNKNOWN_TOKEN',
        'error': 'Synthetic access token expiry.',
        'soft_logout': false,
      });
      return;
    }
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    _clients.add(client);
    try {
      final outgoing = await client.openUrl(
        request.method,
        upstream.resolveUri(request.uri),
      );
      outgoing.followRedirects = false;
      request.headers.forEach((name, values) {
        if ({
          'host',
          'content-length',
          'transfer-encoding',
          'connection',
          'accept-encoding',
        }.contains(name.toLowerCase())) {
          return;
        }
        outgoing.headers.set(name, values);
      });
      if (authorization == 'Bearer $rotatedAccess') {
        outgoing.headers.set(
          HttpHeaders.authorizationHeader,
          'Bearer $_upstreamAccess',
        );
      }
      outgoing.add(await readBounded(request, 17 * 1024 * 1024));
      final response = await outgoing.close();
      var bytes = await readBounded(response, 64 * 1024 * 1024);
      if (response.statusCode == 200 &&
          (path == '/.well-known/matrix/client' || path.endsWith('/login'))) {
        final data = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
        if (path == '/.well-known/matrix/client') {
          data['m.homeserver'] = {'base_url': url};
        } else if (data['well_known'] is Map) {
          data['well_known']['m.homeserver'] = {'base_url': url};
        }
        bytes = utf8.encode(jsonEncode(data));
      }
      request.response.statusCode = response.statusCode;
      request.response.headers.contentType = ContentType.json;
      request.response.add(bytes);
      await request.response.close();
    } finally {
      _clients.remove(client);
      client.close(force: true);
    }
  }

  Future<void> close() async {
    if (!releaseToken.isCompleted) releaseToken.complete();
    for (final client in _clients.toList()) {
      client.close(force: true);
    }
    await server.close(force: true);
    await _subscription.cancel();
  }
}
