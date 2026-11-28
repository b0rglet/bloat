import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat/core/mobile_push.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/platform/account_registry.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// UnifiedPush from homeserver to alert, on an Android emulator or device. Run
/// it with `--flavor unifiedpush` and the homeserver's and gateway's ports as
/// `--dart-define=BLOAT_ANDROID_FIXTURE_PORT=…` and
/// `--dart-define=BLOAT_ANDROID_PUSH_GATEWAY_PORT=…`.
///
/// The host runs the disposable homeserver (with `ip_range_denylist: []`) and
/// tool/android_push_gateway.dart, forwards both ports with `adb reverse`, and
/// installs tool/android/push_test_distributor, configured with the gateway's
/// base URL. Run the test through tool/android_integration_test.dart, which
/// grants the notification permission once Bloat is installed. While it runs,
/// the host follows the gateway's `STEP` lines: `home` (press Home), then
/// `tap` (tap the "New message" alert).
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a UnifiedPush notification shows an alert that opens its room', (
    tester,
  ) async {
    const port = int.fromEnvironment('BLOAT_ANDROID_FIXTURE_PORT');
    const gatewayPort = int.fromEnvironment('BLOAT_ANDROID_PUSH_GATEWAY_PORT');
    expect(port, greaterThan(0), reason: 'Pass the homeserver port');
    expect(gatewayPort, greaterThan(0), reason: 'Pass the gateway port');
    expect(MobilePushTransport.current, MobilePushTransport.unifiedPush);
    final server = Uri.parse('http://127.0.0.1:$port');
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    final id = secureRandomHex(8);
    final password = secureRandomHex(24);
    final registry = AccountRegistry(namespace: 'bloat.android.push.$id');
    final root = await Directory.systemTemp.createTemp('bloat-android-push-');
    addTearDown(() => client.close(force: true));
    addTearDown(() async {
      for (final account in await registry.list()) {
        await registry.vaultForAccount(account.storeId).delete();
      }
      if (await root.exists()) await root.delete(recursive: true);
    });

    Future<Map<String, dynamic>> request(
      String method,
      String path, {
      Map<String, Object?>? body,
      String? token,
      bool allowChallenge = false,
    }) async {
      final req = await client.openUrl(method, server.resolve(path));
      if (token != null) req.headers.set('Authorization', 'Bearer $token');
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
      }
      final response = await req.close();
      final data = jsonDecode(
        await utf8.decoder.bind(response).join(),
      ) as Map<String, dynamic>;
      if (response.statusCode >= 300 &&
          !(allowChallenge && response.statusCode == 401)) {
        throw StateError('Fixture returned HTTP ${response.statusCode}');
      }
      return data;
    }

    Future<Map<String, dynamic>> register(String username) async {
      final auth = <String, Object?>{'type': 'm.login.dummy'};
      final user = {'username': username, 'password': password, 'auth': auth};
      var registration = await request(
        'POST',
        '/_matrix/client/v3/register',
        body: user,
        allowChallenge: true,
      );
      if (registration['session'] case final String session) {
        auth['session'] = session;
        registration = await request(
          'POST',
          '/_matrix/client/v3/register',
          body: user,
        );
      }
      return registration;
    }

    Future<void> until(
      FutureOr<bool> Function() condition,
      String description, {
      Duration timeout = const Duration(seconds: 60),
    }) async {
      final deadline = DateTime.now().add(timeout);
      while (!await condition()) {
        if (DateTime.now().isAfter(deadline)) fail('Timed out: $description');
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      debugPrint(description);
    }

    // Asks the host for an action through the test gateway; prints from a
    // device test reach only the test runner.
    Future<void> ask(String step) async {
      debugPrint('Asking the host to $step');
      final req = await client.getUrl(
        Uri.parse('http://127.0.0.1:$gatewayPort/test/$step'),
      );
      await (await req.close()).drain<void>();
    }

    // The person using the app, through another of their devices, and a
    // second person who writes to them in a room for two.
    final own = await register('push$id');
    final ownToken = own['access_token'] as String;
    final peer = await register('pushpeer$id');
    final peerToken = peer['access_token'] as String;
    final created = await request(
      'POST',
      '/_matrix/client/v3/createRoom',
      token: peerToken,
      body: {
        'preset': 'private_chat',
        'invite': [own['user_id']],
      },
    );
    final roomId = created['room_id'] as String;
    final room = Uri.encodeComponent(roomId);
    await request(
      'POST',
      '/_matrix/client/v3/join/$room',
      token: ownToken,
      body: const {},
    );

    final backend = await NativeBackend.login(
      homeserver: server.toString(),
      username: 'push$id',
      password: password,
      registry: registry,
      storageRoot: root.path,
    );
    addTearDown(backend.shutdown);
    final account = backend.notificationAccountId;
    final service = MobilePushService(
      transport: MobilePushTransport.unifiedPush,
    );
    final opened = Completer<MobilePushTarget>();
    await service.start(() {}, (target) {
      if (!opened.isCompleted) opened.complete(target);
    });
    addTearDown(service.dispose);
    final push = MobilePushAccount(
      account,
      backend,
      service,
      registry: registry,
    );
    addTearDown(push.dispose);

    debugPrint('Waiting for the host to grant the notification permission');
    await until(
      () async =>
          (await service.registration(false))['permission'] == 'allowed',
      'Notifications are allowed',
    );
    // One request registers with the distributor; later refreshes only read
    // the endpoint and gateway once they arrive.
    await push.refresh(request: true);
    await until(() async {
      await push.refresh();
      return push.status == 'On for this account.';
    }, 'Registered through the test distributor');

    // The homeserver holds an event-ID-only pusher for the distributor's
    // endpoint, at the gateway its server reported, named for Android.
    final pushers =
        (await request(
              'GET',
              '/_matrix/client/v3/pushers',
              token: ownToken,
            ))['pushers']
            as List;
    final pusher = pushers.cast<Map<String, dynamic>>().singleWhere(
      (pusher) => pusher['app_id'] == service.appId,
    );
    final gateway = 'http://127.0.0.1:$gatewayPort/_matrix/push/v1/notify';
    expect(pusher['pushkey'], startsWith('http://127.0.0.1:$gatewayPort/up/'));
    expect(pusher['device_display_name'], 'Bloat for Android');
    expect(pusher['data'], {
      'url': gateway,
      'format': 'event_id_only',
      'default_payload': {'bloat_account': account},
    });

    // Bloat shows no alert while it is in the foreground.
    await ask('home');
    await Future<void>.delayed(const Duration(seconds: 8));
    final sent = await request(
      'PUT',
      '/_matrix/client/v3/rooms/$room/send/m.room.message/push$id',
      token: peerToken,
      body: {'msgtype': 'm.text', 'body': 'Are you there?'},
    );
    final eventId = sent['event_id'] as String;
    late List<Object?> alerts;
    await until(() async {
      alerts =
          await MobilePushService.channel.invokeListMethod<Object?>(
            'delivered',
            account,
          ) ??
          const [];
      return alerts.isNotEmpty;
    }, 'The alert is in the notification shade');
    expect(alerts.single, {
      'id': '$account/$eventId',
      'room': roomId,
      'event': eventId,
    });

    await ask('tap');
    final target = await opened.future.timeout(const Duration(minutes: 2));
    expect(target, (account: account, room: roomId, event: eventId));
    debugPrint('Tapping the alert opened its room');

    // Opting out removes the pusher from the homeserver.
    await push.refresh(enable: false);
    final remaining =
        (await request(
              'GET',
              '/_matrix/client/v3/pushers',
              token: ownToken,
            ))['pushers']
            as List;
    expect(remaining, isEmpty);
    await service.unregister();
  });
}
