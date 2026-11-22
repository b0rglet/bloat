// Public sign-in errors over the real native wire and an owned loopback server.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart';
import 'package:test/test.dart';

import 'store_fixture.dart';

const _username = 'fixture-discovery-user';
const _password = 'fixture-discovery-password';
const _secret = 'fixture-discovery-store-secret-at-least-32-bytes';
const _detail = 'fixture-discovery-response-detail';
const _clientId = 'fixture-discovery-client';
const _wellKnown = '/.well-known/matrix/client';
const _versions = '/_matrix/client/versions';

Future<void> _checkDiscovery({
  required bool browser,
  required int status,
}) async {
  final directory = await Directory.systemTemp.createTemp('bloat-discovery-');
  HttpServer? server;
  Future<void>? pending;
  try {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final origin = 'http://127.0.0.1:${server.port}';
    final paths = <String>[];
    var requestBytes = 0, authorized = false;
    server.listen((request) async {
      try {
        paths.add(request.uri.path);
        authorized |=
            request.headers.value(HttpHeaders.authorizationHeader) != null;
        await for (final bytes in request) {
          requestBytes += bytes.length;
        }
        final responseStatus = request.uri.path == _versions
            ? status
            : HttpStatus.notFound;
        request.response
          ..statusCode = responseStatus
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'errcode': responseStatus == HttpStatus.notFound
                  ? 'M_NOT_FOUND'
                  : 'M_UNKNOWN',
              'error': _detail,
            }),
          );
        await request.response.close();
      } on HttpException {
        // A deadline or teardown can close a request before the fixture replies.
      } on SocketException {
        // The owned server is force-closed during teardown.
      }
    });

    // Dispose even an unexpected late success after the test's deadline.
    pending = browser
        ? BrowserSignIn.begin(
            homeserver: origin,
            dataPath: directory.path,
            storeSecret: _secret,
            clientId: _clientId,
          ).then((handle) => handle.dispose())
        : ChatSession.login(
            homeserver: origin,
            username: _username,
            password: _password,
            dataPath: directory.path,
            storeSecret: _secret,
          ).then((handle) => handle.dispose());
    final forbidden = [
      _username,
      _password,
      _secret,
      _detail,
      _clientId,
      origin,
      directory.path,
    ];
    await expectLater(
      pending.timeout(const Duration(seconds: 25)),
      throwsA(
        isA<CoreError>()
            .having((error) => error.kind, 'kind', CoreErrorKind.network)
            .having(
              (error) => error.retryable,
              'retryable',
              status == HttpStatus.serviceUnavailable,
            )
            .having(
              (error) => forbidden.any(error.message.contains),
              'contains sensitive fixture data',
              isFalse,
            ),
      ),
    );
    expect(paths, containsAll([_wellKnown, _versions]));
    expect(paths, everyElement(anyOf(_wellKnown, _versions)));
    expect(
      requestBytes,
      0,
      reason: 'Discovery must not submit login credentials.',
    );
    expect(authorized, isFalse);
  } finally {
    await server?.close(force: true);
    try {
      await pending?.timeout(const Duration(seconds: 5));
    } catch (_) {
      // The expected discovery failure was checked above. Closing the server
      // also settles a request that exceeded the main deadline where possible.
    }
    await deleteFixtureStore(directory);
  }
}

void main() {
  for (final browser in [false, true]) {
    test(
      '${browser ? 'browser' : 'password'} sign-in preserves fallback discovery errors through the native wire',
      () async {
        for (final status in [
          HttpStatus.serviceUnavailable,
          HttpStatus.notFound,
        ]) {
          await _checkDiscovery(browser: browser, status: status);
        }
      },
      timeout: const Timeout(Duration(seconds: 70)),
    );
  }
}
