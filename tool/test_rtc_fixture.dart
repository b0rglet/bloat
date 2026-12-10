/// Headless end-to-end check of the disposable MatrixRTC backend: real Tuwunel
/// OpenID tokens, the real authorization service and the real LiveKit SFU.
/// Needs macOS or Linux with Nix; no GUI, Keychain or prompts.
@Timeout(Duration(minutes: 8))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'matrix_fixture.dart';
import 'rtc_fixture.dart';

/// Joins the SFU's signalling channel with [jwt] and waits for its first
/// server message (the join response). Throws if LiveKit refuses the token.
Future<WebSocket> joinSignal(String livekitUrl, String jwt) async {
  final socket = await WebSocket.connect(
    '$livekitUrl/rtc?access_token=${Uri.encodeQueryComponent(jwt)}'
    '&auto_subscribe=0&protocol=15&sdk=go&version=2.0.0',
  ).timeout(const Duration(seconds: 15));
  final first = Completer<Object?>();
  socket.listen(
    (message) {
      if (!first.isCompleted) first.complete(message);
    },
    onError: (Object error) {
      if (!first.isCompleted) first.completeError(error);
    },
    onDone: () {
      if (!first.isCompleted) {
        first.completeError(StateError('LiveKit closed the signal channel.'));
      }
    },
  );
  final message = await first.future.timeout(const Duration(seconds: 15));
  if (message is! List<int> || message.isEmpty) {
    await socket.close();
    throw StateError('LiveKit did not send a binary join response.');
  }
  return socket;
}

void main() {
  test('LiveKit configuration binds only loopback listeners', () {
    final config = livekitConfiguration(
      signalPort: 1,
      udpPort: 2,
      authPort: 3,
      apiKey: 'key',
    );
    expect(config['bind_addresses'], ['127.0.0.1']);
    final rtc = config['rtc'] as Map;
    expect(rtc['tcp_port'], 0);
    expect(rtc['use_external_ip'], isFalse);
    expect((rtc['ips'] as Map)['includes'], ['127.0.0.1/32']);
    expect((config['room'] as Map)['auto_create'], isFalse);
    expect((config['webhook'] as Map)['urls'], [
      'http://127.0.0.1:3/sfu_webhook',
    ]);
  });

  group('disposable MatrixRTC stack', () {
    late LocalRtcStack stack;
    setUpAll(() async {
      stack = await LocalRtcStack.start();
    });
    tearDownAll(() async => stack.stop());

    test('the homeserver advertises the LiveKit transport both ways', () async {
      final user = await stack.createUser('discovery');
      final expected = [
        {'type': 'livekit', 'livekit_service_url': stack.authServiceUrl},
      ];
      final wellKnown = await matrixRequest(
        stack.homeserverUrl,
        '/.well-known/matrix/client',
      );
      expect(wellKnown['org.matrix.msc4143.rtc_foci'], expected);
      final transports = await matrixRequest(
        stack.homeserverUrl,
        '/_matrix/client/unstable/org.matrix.msc4143/rtc/transports',
        token: user.accessToken,
      );
      expect(transports['rtc_transports'], expected);
      final versions = await matrixRequest(
        stack.homeserverUrl,
        '/_matrix/client/versions',
      );
      expect(versions['unstable_features']['org.matrix.msc4143'], isTrue);
    });

    test('federation stays off; the TLS front serves only userinfo', () async {
      await expectLater(
        matrixRequest(stack.homeserverUrl, '/_matrix/federation/v1/version'),
        throwsA(
          isA<MatrixHttpException>().having((e) => e.statusCode, 'status', 403),
        ),
      );
      final client = HttpClient(
        context: SecurityContext(withTrustedRoots: false)
          ..setTrustedCertificates(stack.certificateAuthority.path),
      )..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));
      Future<(int, Map)> get(String path) async {
        final response = await (await client.getUrl(
          Uri.parse('https://${stack.serverName}$path'),
        )).close();
        final body = jsonDecode(await utf8.decodeStream(response)) as Map;
        return (response.statusCode, body);
      }

      final before = stack.userinfoRequests;
      final (versionStatus, _) = await get('/_matrix/federation/v1/version');
      expect(versionStatus, 404);
      final (status, body) = await get(
        '/_matrix/federation/v1/openid/userinfo?access_token=${fixtureSecret(16)}',
      );
      expect(status, 401);
      // Tuwunel 1.9.4 answers M_UNAUTHORIZED (the spec names M_UNKNOWN_TOKEN).
      expect(body['errcode'], anyOf('M_UNAUTHORIZED', 'M_UNKNOWN_TOKEN'));
      expect(stack.userinfoRequests, before + 1);
    });

    test(
      'two users exchange OpenID tokens for LiveKit grants the SFU accepts',
      () async {
        final alice = await stack.createUser('alice');
        final bob = await stack.createUser('bob');
        final room = await matrixRequest(
          stack.homeserverUrl,
          '/_matrix/client/v3/createRoom',
          token: alice.accessToken,
          body: {
            'preset': 'private_chat',
            'invite': [bob.userId],
          },
        );
        final roomId = room['room_id'] as String;
        await matrixRequest(
          stack.homeserverUrl,
          '/_matrix/client/v3/join/${Uri.encodeComponent(roomId)}',
          token: bob.accessToken,
          body: {},
        );

        final grants = <LiveKitGrant>[];
        for (final user in [alice, bob]) {
          final openId = await stack.openIdToken(user);
          expect(openId['matrix_server_name'], stack.serverName);
          grants.add(
            await stack.requestLiveKitToken(
              openIdToken: openId,
              roomId: roomId,
              memberId: '${user.deviceId}_m.call',
              claimedUserId: user.userId,
              claimedDeviceId: user.deviceId,
            ),
          );
        }
        expect(stack.userinfoRequests, greaterThanOrEqualTo(2));
        for (final grant in grants) {
          expect(grant.url, stack.livekitUrl);
          expect(grant.claims['video']['roomJoin'], isTrue);
        }
        final livekitRoom = grants.first.claims['video']['room'] as String;
        expect(grants.last.claims['video']['room'], livekitRoom);
        final identities = {for (final g in grants) g.claims['sub'] as String};
        expect(identities, hasLength(2));

        // The homeserver, not the request, decides the user: a token for
        // Alice cannot claim Bob, and an unknown token is refused.
        await expectLater(
          stack.requestLiveKitToken(
            openIdToken: await stack.openIdToken(alice),
            roomId: roomId,
            memberId: 'forged',
            claimedUserId: bob.userId,
            claimedDeviceId: bob.deviceId,
          ),
          throwsA(
            isA<MatrixHttpException>().having(
              (e) => e.statusCode,
              'status',
              401,
            ),
          ),
        );
        await expectLater(
          stack.requestLiveKitToken(
            openIdToken: {
              'access_token': fixtureSecret(16),
              'token_type': 'Bearer',
              'matrix_server_name': stack.serverName,
              'expires_in': 3600,
            },
            roomId: roomId,
            memberId: 'unknown',
            claimedUserId: alice.userId,
            claimedDeviceId: alice.deviceId,
          ),
          throwsA(
            isA<MatrixHttpException>().having(
              (e) => e.statusCode,
              'status',
              401,
            ),
          ),
        );

        // LiveKit admits both grants and refuses a grant with a bad signature.
        final sockets = <WebSocket>[];
        try {
          for (final grant in grants) {
            sockets.add(await joinSignal(stack.livekitUrl, grant.jwt));
          }
          final listed = await stack.roomService('ListParticipants', {
            'room': livekitRoom,
          }, room: livekitRoom);
          expect({
            for (final p in listed['participants'] as List)
              (p as Map)['identity'],
          }, identities);
          final cli = await stack.lk([
            'room',
            'participants',
            'list',
            livekitRoom,
          ]);
          expect(cli.exitCode, 0, reason: 'lk exited ${cli.exitCode}');
          for (final identity in identities) {
            expect(cli.stdout as String, contains(identity));
          }
          final jwt = grants.first.jwt;
          final tampered =
              '${jwt.substring(0, jwt.lastIndexOf('.') + 1)}'
              '${base64Url.encode(List.filled(32, 7)).replaceAll('=', '')}';
          await expectLater(
            joinSignal(stack.livekitUrl, tampered),
            throwsA(isA<WebSocketException>()),
          );
        } finally {
          for (final socket in sockets) {
            await socket.close();
          }
        }
      },
    );

    test(
      'the pinned Tuwunel does not implement MSC4140 delayed events',
      () async {
        final user = await stack.createUser('delayed');
        final versions = await matrixRequest(
          stack.homeserverUrl,
          '/_matrix/client/versions',
        );
        expect(
          (versions['unstable_features'] as Map).containsKey(
            'org.matrix.msc4140',
          ),
          isFalse,
        );
        await expectLater(
          matrixRequest(
            stack.homeserverUrl,
            '/_matrix/client/unstable/org.matrix.msc4140/delayed_events',
            token: user.accessToken,
          ),
          throwsA(
            isA<MatrixHttpException>().having(
              (e) => e.statusCode,
              'status',
              404,
            ),
          ),
        );
        final room = await matrixRequest(
          stack.homeserverUrl,
          '/_matrix/client/v3/createRoom',
          token: user.accessToken,
          body: {'preset': 'private_chat'},
        );
        final roomId = Uri.encodeComponent(room['room_id'] as String);
        final type = 'org.matrix.msc3401.call.member';
        final key = Uri.encodeComponent('_${user.userId}_${user.deviceId}');
        // A delayed send is not scheduled: the delay parameter is ignored and
        // the state event takes effect at once, without a delay_id.
        final sent = await matrixRequest(
          stack.homeserverUrl,
          '/_matrix/client/v3/rooms/$roomId/state/$type/$key'
          '?org.matrix.msc4140.delay=600000',
          token: user.accessToken,
          method: 'PUT',
          body: {},
        );
        expect((sent as Map).containsKey('delay_id'), isFalse);
        expect(sent['event_id'], isA<String>());
        expect(
          await matrixRequest(
            stack.homeserverUrl,
            '/_matrix/client/v3/rooms/$roomId/state/$type/$key',
            token: user.accessToken,
          ),
          <String, dynamic>{},
        );
      },
    );

    test(
      'stop terminates the services and removes the run directory',
      () async {
        final directory = stack.directory;
        final ports = [stack.authPort, stack.signalPort];
        expect(stack.isRunning, isTrue);
        expect(
          File('${directory.path}/livekit.keys').statSync().modeString(),
          'rw-------',
        );
        await stack.stop();
        expect(await directory.exists(), isFalse);
        expect(stack.isRunning, isFalse);
        for (final port in ports) {
          await expectLater(
            Socket.connect(
              InternetAddress.loopbackIPv4,
              port,
              timeout: const Duration(seconds: 2),
            ),
            throwsA(isA<SocketException>()),
          );
        }
      },
    );
  });
}
