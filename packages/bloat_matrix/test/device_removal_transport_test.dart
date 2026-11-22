// Real native handle ownership over an owned loopback UIAA fixture. No account
// outside this process, OS credential storage or production service is used.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart';
import 'package:bloat_matrix/src/ffi/bindings.dart' as ffi;
import 'package:bloat_matrix/src/ffi/transport.dart';
import 'package:bloat_matrix/src/ffi/wire.dart';
import 'package:test/test.dart';

import 'store_fixture.dart';

const _secret = 'fixture-device-removal-store-secret-at-least-32-bytes';

Matcher _error(CoreErrorKind kind) =>
    throwsA(isA<CoreError>().having((value) => value.kind, 'kind', kind));

class _Fixture {
  _Fixture(this.server, this.directory);
  final HttpServer server;
  final Directory directory;
  late final ChatSession session;
  bool immediate = false, rejectPassword = false;
  ({int status, String code})? beginError;
  int starts = 0;
  final submittedSessions = <String>[];
  Completer<void>? beginGate, submitGate, sawBegin, sawSubmit;

  static Future<_Fixture> open() async {
    final fixture = _Fixture(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      await Directory.systemTemp.createTemp('bloat-device-handle-'),
    );
    fixture.server.listen((request) => unawaited(fixture.respond(request)));
    try {
      fixture.session = await ChatSession.login(
        homeserver: 'http://127.0.0.1:${fixture.server.port}',
        username: 'fixture',
        password: 'synthetic-login-password',
        dataPath: fixture.directory.path,
        storeSecret: _secret,
      ).timeout(const Duration(seconds: 10));
      return fixture;
    } catch (_) {
      await fixture.server.close(force: true);
      await deleteFixtureStore(fixture.directory);
      rethrow;
    }
  }

  Future<void> respond(HttpRequest request) async {
    try {
      var status = HttpStatus.notFound;
      Object body = {'errcode': 'M_NOT_FOUND'};
      if (request.uri.path.endsWith('/versions')) {
        status = HttpStatus.ok;
        body = {
          'versions': ['v1.15'],
        };
      } else if (request.uri.path.endsWith('/login')) {
        await request.drain<void>();
        status = HttpStatus.ok;
        body = {
          'user_id': '@fixture:localhost',
          'device_id': 'SELF',
          'access_token': 'synthetic-device-removal-token',
        };
      } else if (request.uri.path.endsWith('/delete_devices')) {
        final input =
            jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        final auth = input['auth'] as Map?;
        if (auth == null) {
          final challenge = 'challenge-${++starts}';
          if (sawBegin?.isCompleted == false) sawBegin!.complete();
          await beginGate?.future;
          status = immediate ? HttpStatus.ok : HttpStatus.unauthorized;
          body = immediate
              ? <String, Object>{}
              : {
                  'session': challenge,
                  'flows': [
                    {
                      'stages': ['m.login.password'],
                    },
                  ],
                  'params': <String, Object>{},
                };
          if (beginError case final failure?) {
            status = failure.status;
            body = {
              'errcode': failure.code,
              'error': 'fixture response synthetic-device-removal-token',
            };
          }
        } else {
          submittedSessions.add(auth['session'] as String);
          if (sawSubmit?.isCompleted == false) sawSubmit!.complete();
          await submitGate?.future;
          status = rejectPassword ? HttpStatus.unauthorized : HttpStatus.ok;
          body = rejectPassword
              ? {
                  'session': auth['session'],
                  'flows': [
                    {
                      'stages': ['m.login.password'],
                    },
                  ],
                  'params': <String, Object>{},
                  'errcode': 'M_FORBIDDEN',
                  'error': 'synthetic password rejection',
                }
              : <String, Object>{};
        }
      }
      request.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(body));
      await request.response.close();
    } catch (_) {
      // Cancellation may close a held connection before the fixture replies.
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<DeviceRemovalAttempt> begin() async => (await session
      .beginDeviceRemoval('OTHER')
      .timeout(const Duration(seconds: 5)))!;

  Future<void> close() async {
    for (final gate in [beginGate, submitGate]) {
      if (gate != null && !gate.isCompleted) gate.complete();
    }
    var shutDown = false;
    try {
      if (!isReleased(session)) {
        await session.shutdown().timeout(const Duration(seconds: 5));
        shutDown = true;
        await directory.delete(recursive: true);
      }
    } finally {
      session.dispose();
      await server.close(force: true);
      if (!shutDown) await deleteFixtureStore(directory);
    }
  }
}

void main() {
  late _Fixture fixture;
  setUp(() async {
    fixture = await _Fixture.open();
    addTearDown(fixture.close);
  });

  test(
    'ABI 18 immediate removal returns null without an attempt handle',
    () async {
      fixture.immediate = true;
      expect(await fixture.session.beginDeviceRemoval('OTHER'), isNull);
      expect(fixture.starts, 1);
      expect(fixture.submittedSessions, isEmpty);
    },
  );

  for (final failure in [
    (
      status: HttpStatus.unauthorized,
      code: 'M_UNKNOWN_TOKEN',
      kind: CoreErrorKind.sessionExpired,
    ),
    (
      status: HttpStatus.forbidden,
      code: 'M_FORBIDDEN',
      kind: CoreErrorKind.network,
    ),
    (
      status: HttpStatus.notFound,
      code: 'M_UNRECOGNIZED',
      kind: CoreErrorKind.network,
    ),
  ]) {
    test(
      'initial device-removal ${failure.code} preserves permanent error across ABI',
      () async {
        fixture.beginError = (status: failure.status, code: failure.code);
        await expectLater(
          fixture.session.beginDeviceRemoval('OTHER'),
          throwsA(
            isA<CoreError>()
                .having((value) => value.kind, 'kind', failure.kind)
                .having((value) => value.retryable, 'retryable', isFalse)
                .having(
                  (value) => value.message,
                  'safe message before any password submission',
                  allOf(
                    isNot(contains('password')),
                    isNot(contains('synthetic-device-removal-token')),
                    isNot(contains('fixture response')),
                    isNot(contains('127.0.0.1')),
                  ),
                ),
          ),
        );
        expect(fixture.starts, 1);
        expect(fixture.submittedSessions, isEmpty);
        fixture.beginError = null;
        final retry = await fixture.begin();
        await retry.submitPassword('correct');
        expect(isReleased(retry), isTrue);
        expect(fixture.starts, 2);
        expect(fixture.submittedSessions, ['challenge-2']);
      },
    );
  }

  test('claimed attempt disposes after wrong password and retries with a fresh challenge', () async {
    final failed = await fixture.begin();
    fixture.rejectPassword = true;
    await expectLater(
      failed.submitPassword('wrong'),
      _error(CoreErrorKind.authentication),
    );
    expect(isReleased(failed), isTrue);
    await expectLater(
      failed.submitPassword('correct'),
      _error(CoreErrorKind.closed),
    );
    fixture.rejectPassword = false;
    final retry = await fixture.begin();
    await retry.submitPassword('correct');
    expect(isReleased(retry), isTrue);
    expect(fixture.submittedSessions, ['challenge-1', 'challenge-2']);
  });

  test(
    'local password validation still consumes and disposes its attempt',
    () async {
      final invalid = await fixture.begin();
      await expectLater(
        invalid.submitPassword(''),
        _error(CoreErrorKind.invalidInput),
      );
      expect(isReleased(invalid), isTrue);
      await expectLater(
        invalid.submitPassword('correct'),
        _error(CoreErrorKind.closed),
      );
      final retry = await fixture.begin();
      await retry.submitPassword('correct');
      expect(fixture.submittedSessions, ['challenge-2']);
    },
  );

  test('obsolete begin arguments and malformed submissions reject before consuming a challenge', () async {
    await expectLater(
      NativeTransport.instance.call<void>(
        78,
        handleId(fixture.session),
        WireWriter()
          ..string('OTHER')
          ..optionalString(null),
        (reader) {},
      ),
      _error(CoreErrorKind.invalidInput),
    );
    expect(fixture.starts, 0);
    final attempt = await fixture.begin();
    await expectLater(
      NativeTransport.instance.call<void>(
        92,
        handleId(attempt),
        WireWriter()
          ..string('correct')
          ..u32(1),
        (reader) {},
      ),
      _error(CoreErrorKind.invalidInput),
    );
    expect(fixture.submittedSessions, isEmpty);
    await attempt.submitPassword('correct');
    expect(fixture.submittedSessions, ['challenge-1']);
  });

  test('explicit attempt disposal and parent disposal synchronously invalidate wrappers', () async {
    final cancelled = await fixture.begin();
    cancelled.dispose();
    await expectLater(
      cancelled.submitPassword('unused'),
      _error(CoreErrorKind.closed),
    );
    final owned = await fixture.begin();
    fixture.session.dispose();
    expect(isReleased(owned), isTrue);
    await expectLater(
      owned.submitPassword('unused'),
      _error(CoreErrorKind.closed),
    );
    expect(fixture.submittedSessions, isEmpty);
  });

  test(
    'duplicate Dart and raw ABI submissions do not cancel the first request',
    () async {
      final attempt = await fixture.begin();
      fixture.submitGate = Completer<void>();
      fixture.sawSubmit = Completer<void>();
      final first = attempt.submitPassword('correct');
      await fixture.sawSubmit!.future.timeout(const Duration(seconds: 5));
      await expectLater(
        attempt.submitPassword('duplicate'),
        _error(CoreErrorKind.closed),
      );
      expect(isReleased(attempt), isFalse);
      await expectLater(
        NativeTransport.instance.call<void>(
          92,
          handleId(attempt),
          WireWriter()..string('duplicate'),
          (reader) {},
        ),
        _error(CoreErrorKind.closed),
      );
      expect(fixture.submittedSessions, ['challenge-1']);
      fixture.submitGate!.complete();
      await first.timeout(const Duration(seconds: 5));
      expect(isReleased(attempt), isTrue);
    },
  );

  test('disposal cancels an in-flight password request without waiting for its reply', () async {
    final attempt = await fixture.begin();
    fixture.submitGate = Completer<void>();
    fixture.sawSubmit = Completer<void>();
    final submitted = attempt.submitPassword('correct');
    final rejected = expectLater(submitted, _error(CoreErrorKind.closed));
    await fixture.sawSubmit!.future.timeout(const Duration(seconds: 5));
    attempt.dispose();
    await rejected.timeout(const Duration(seconds: 2));
    expect(fixture.submitGate!.isCompleted, isFalse);
    expect(fixture.submittedSessions, ['challenge-1']);
  });

  test(
    'a begin reply cannot escape a parent disposed during the request',
    () async {
      fixture.beginGate = Completer<void>();
      fixture.sawBegin = Completer<void>();
      final begun = fixture.session.beginDeviceRemoval('OTHER');
      final rejected = expectLater(begun, _error(CoreErrorKind.closed));
      await fixture.sawBegin!.future.timeout(const Duration(seconds: 5));
      fixture.session.dispose();
      await rejected.timeout(const Duration(seconds: 2));
      fixture.beginGate!.complete();
      expect(fixture.submittedSessions, isEmpty);
    },
  );

  test('native parent handle release invalidates an independently retained attempt', () async {
    final attempt = await fixture.begin();
    // Bypass Dart child disposal to exercise the native parent-stop linkage.
    ffi.bloat_handle_release(handleId(fixture.session));
    try {
      await expectLater(
        attempt.submitPassword('unused'),
        _error(CoreErrorKind.closed),
      );
      expect(fixture.submittedSessions, isEmpty);
    } finally {
      fixture.session.dispose();
    }
  });
}
