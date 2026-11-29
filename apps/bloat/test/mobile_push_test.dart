import 'dart:convert';

import 'package:bloat/core/mobile_push.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/platform/account_registry.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';

import 'support/secure_storage.dart';

class _Push extends MobilePushService {
  _Push({
    super.transport,
    super.gateway = 'https://push.example/_matrix/push/v1/notify',
  });
  var state = <Object?, Object?>{'permission': 'allowed', 'token': 'first'};
  final requests = <bool>[];
  final interactive = <bool>[];
  final clears = <String>[];
  @override
  Future<void> clear(String id) async => clears.add(id);
  @override
  Future<Map<Object?, Object?>> registration(
    bool request, {
    bool interactive = false,
  }) async {
    requests.add(request);
    this.interactive.add(interactive);
    return state;
  }
}

class _Backend implements MobilePushBackend {
  final calls = <(String, String?)>[];
  final registrations = <(String, Map<String, Object?>)>[];
  bool fail = false;
  @override
  Future<void> configurePush(
    String appId,
    String key,
    String? gateway, {
    String deviceName = 'Bloat',
    Map<String, Object?> payload = const {},
  }) async {
    calls.add((key, gateway));
    if (gateway != null) registrations.add((deviceName, payload));
    if (fail) throw StateError('offline');
  }
}

void main() {
  const id = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  TestWidgetsFlutterBinding.ensureInitialized();
  test('iOS gets a bool and Android whether the person asked', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final arguments = <Object?>[];
    messenger.setMockMethodCallHandler(MobilePushService.channel, (call) async {
      if (call.method == 'registration') arguments.add(call.arguments);
      return {'permission': 'allowed'};
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(MobilePushService.channel, null),
    );
    await MobilePushService().registration(true, interactive: true);
    await MobilePushService(transport: MobilePushTransport.unifiedPush)
        .registration(true, interactive: true);
    await MobilePushService(transport: MobilePushTransport.fcm)
        .registration(false);
    expect(arguments, [
      true,
      {'request': true, 'interactive': true},
      {'request': false, 'interactive': false},
    ]);
  });

  test('withdraws only delivered event identifiers that were read', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(MobilePushService.channel, (call) async {
      calls.add(call);
      if (call.method == 'delivered') {
        expect(call.arguments, id);
        return [
          {'room': '!first:test', 'event': r'$read', 'id': 'first'},
          {'room': '!first:test', 'event': r'$unread', 'id': 'second'},
          {'room': '!other:test', 'event': r'$read', 'id': 'third'},
        ];
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(MobilePushService.channel, null),
    );
    await MobilePushService().clearViewed(
      id,
      (room, event) => room == '!first:test' && event == r'$read',
    );
    expect(calls.map((call) => call.method), ['delivered', 'clearDelivered']);
    expect(calls.last.arguments, {
      'account': id,
      'ids': ['first'],
    });
  });
  late AccountRegistry registry;
  late _Backend backend;
  late _Push service;
  late MobilePushAccount account;

  testWidgets('reading in the app removes the matching delivered alert', (
    tester,
  ) async {
    final reads = ReadTracker({});
    final connected = MobilePushAccount(
      id,
      backend,
      service,
      registry: registry,
      reads: reads,
    );
    addTearDown(() {
      connected.dispose();
      reads.dispose();
    });
    final delivered = {
      'read': {'id': 'read', 'room': '!one:test', 'event': r'$read'},
      'later': {'id': 'later', 'room': '!one:test', 'event': r'$later'},
      'other': {'id': 'other', 'room': '!two:test', 'event': r'$other'},
    };
    final accounts = <Object?>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(MobilePushService.channel, (call) async {
      if (call.method == 'delivered') {
        accounts.add(call.arguments);
        return delivered.values.toList();
      }
      if (call.method == 'clearDelivered') {
        final args = call.arguments as Map;
        accounts.add(args['account']);
        for (final identifier in args['ids'] as List) {
          delivered.remove(identifier);
        }
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(MobilePushService.channel, null),
    );
    reads.markRead(
      const ChatRoom(id: '!one:test', name: 'One', latestEventId: r'$read'),
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(delivered.keys, ['later', 'other']);
    expect(accounts, [id, id]);
  });

  late Map<String, String> data;
  setUp(() async {
    data = <String, String>{};
    registry = AccountRegistry(
      storage: CallbackSecureAppStorage((method, key, value) {
        if (method == 'write') data[key] = value!;
        if (method == 'delete') data.remove(key);
        return data[key];
      }),
    );
    await registry.register(
      const StoredAccount(
        storeId: id,
        storeSecret: 'fixture',
        homeserver: 'https://matrix.example',
        userId: '@a:example',
        deviceId: 'A',
        sessionJson: '{}',
      ),
    );
    backend = _Backend();
    service = _Push();
    account = MobilePushAccount(id, backend, service, registry: registry);
    addTearDown(() => account.dispose());
  });

  test('registers once, survives a missing APNs token, and retires the old key on rotation', () async {
    await Future.wait([account.refresh(request: true), account.refresh()]);
    service.state.remove('token');
    await account.refresh();
    service.state['token'] = 'second';
    await account.refresh();
    expect(backend.calls, [
      ('first', service.gateway),
      ('first', null),
      ('second', service.gateway),
    ]);
    service.state = {'permission': 'denied'};
    await account.refresh();
    expect(account.denied, isTrue);
    expect(backend.calls.last, ('second', null));
    expect(await registry.readPushBinding(id), isNull);
  });

  test(
    'ambiguous registration can be removed after restart and opt-out persists',
    () async {
      backend.fail = true;
      await account.refresh();
      expect((await registry.readPushBinding(id))?.key, 'first');
      account.dispose();
      account = MobilePushAccount(id, backend, service, registry: registry);
      backend.fail = false;
      await account.refresh(enable: false);
      expect(await registry.readPushBinding(id), isNull);
      expect(backend.calls.last, ('first', null));
      expect((await registry.readNotificationPreferences(id)).enabled, isFalse);
      expect(service.requests, [false]);
    },
  );

  test('reauthentication removes a retired pusher before registering the current one', () async {
    final vault = registry.vaultForAccount(id);
    final saved = (await vault.read())!;
    await account.refresh();
    await vault.delete();
    await registry.register(saved);
    account.dispose();
    account = MobilePushAccount(id, backend, service, registry: registry);
    await account.refresh();
    expect(backend.calls, [
      ('first', service.gateway),
      ('first', null),
      ('first', service.gateway),
    ]);
  });

  void retire(String key) {
    data['bloat.retired-pushers.v1'] = jsonEncode([
      {
        'userId': '@a:example',
        'server': 'https://matrix.example',
        'appId': service.appId,
        'key': key,
      },
    ]);
  }

  test('withdrawing an older sign-in with the current token renews the active registration', () async {
    await account.refresh();
    retire('first');
    await account.refresh();
    await account.refresh();
    expect(backend.calls, [
      ('first', service.gateway),
      ('first', null),
      ('first', service.gateway),
    ]);
  });

  test(
    'an offline retirement preserves opt-out and clears local alerts',
    () async {
      await account.refresh();
      retire('older');
      backend.fail = true;
      await account.refresh(enable: false);
      expect((await registry.readNotificationPreferences(id)).enabled, isFalse);
      expect(service.clears, [id]);
    },
  );

  test('an unconfigured build never requests permission or registers with a gateway', () async {
    account.dispose();
    service = _Push(gateway: '');
    account = MobilePushAccount(id, backend, service, registry: registry);
    await account.refresh(request: true);
    expect(service.requests, isEmpty);
    expect(backend.calls, isEmpty);
    expect(account.status, contains('no push gateway'));
  });

  test('iOS registers its alert payload under its own device name', () async {
    await account.refresh();
    final (name, payload) = backend.registrations.single;
    expect(name, 'Bloat for iOS');
    expect(payload, {
      'aps': {'alert': 'New message', 'sound': 'default'},
    });
  });

  group('Android', () {
    void use(MobilePushTransport transport, {String gateway = ''}) {
      account.dispose();
      service = _Push(transport: transport, gateway: gateway);
      account = MobilePushAccount(id, backend, service, registry: registry);
    }

    test(
      'FCM needs the build gateway and posts its own notification',
      () async {
        use(MobilePushTransport.fcm);
        expect(service.appId, 'dev.slopbot.bloat.android');
        await account.refresh(request: true);
        expect(service.requests, isEmpty);
        expect(account.status, contains('no push gateway'));
        use(
          MobilePushTransport.fcm,
          gateway: 'https://push.example/_matrix/push/v1/notify',
        );
        service.state = {'permission': 'undecided', 'unavailable': 'firebase'};
        await account.refresh(request: true);
        expect(account.status, contains('no Firebase project'));
        service.state = {
          'permission': 'allowed',
          'unavailable': 'playServices',
        };
        await account.refresh();
        expect(account.status, contains('Google Play services'));
        expect(backend.calls, isEmpty);
        service.state = {'permission': 'allowed', 'token': 'fcm-token'};
        await account.refresh();
        expect(backend.calls, [('fcm-token', service.gateway)]);
        expect(backend.registrations.single.$1, 'Bloat for Android');
        expect(backend.registrations.single.$2, isEmpty);
        expect(account.status, 'On for this account.');
        service.state = {'permission': 'denied'};
        await account.refresh();
        expect(account.status, contains('Android settings'));
        expect(backend.calls.last, ('fcm-token', null));
      },
    );

    test(
      'UnifiedPush registers with the gateway its distributor reports',
      () async {
        use(MobilePushTransport.unifiedPush);
        expect(service.configured, isTrue);
        service.state = {'permission': 'allowed', 'unavailable': 'distributor'};
        await account.refresh(request: true);
        expect(account.status, contains('Install a UnifiedPush distributor'));
        expect(service.interactive.last, isFalse);
        // Several distributors and the link screen was left without a choice:
        // only a tap opens it again.
        service.state = {
          'permission': 'allowed',
          'unavailable': 'distributorChoice',
        };
        await account.refresh(request: true);
        expect(account.status, 'Tap to choose a UnifiedPush distributor.');
        await account.refresh(request: true, interactive: true);
        expect(service.interactive.last, isTrue);
        service.state = {'permission': 'allowed', 'unavailable': 'endpoint'};
        await account.refresh();
        expect(account.status, contains('too long for Matrix'));
        // The gateway lookup is still running, or failed and will be retried.
        service.state = {
          'permission': 'allowed',
          'token': 'https://push.example/up/endpoint',
        };
        await account.refresh();
        expect(
          account.status,
          'Waiting for UnifiedPush notification registration.',
        );
        service.state['failed'] = true;
        await account.refresh();
        expect(
          account.status,
          'UnifiedPush registration failed. Tap to retry.',
        );
        // No Matrix gateway on the distributor's server: Bloat never falls back
        // to a public one.
        for (final gateway in [
          null,
          'http://push.example/_matrix/push/v1/notify',
          'https://push.example/_matrix/push/v1/notify?token=x',
        ]) {
          service.state = {
            'permission': 'allowed',
            'token': 'https://push.example/up/endpoint',
            'gateway': ?gateway,
            if (gateway == null) 'noGateway': true,
          };
          await account.refresh();
          expect(account.status, contains('does not relay Matrix'));
        }
        expect(backend.calls, isEmpty);
        service.state['gateway'] =
            'https://push.example/_matrix/push/v1/notify';
        await account.refresh();
        expect(backend.calls, [
          (
            'https://push.example/up/endpoint',
            'https://push.example/_matrix/push/v1/notify',
          ),
        ]);
        expect(backend.registrations.single.$1, 'Bloat for Android');
        expect(backend.registrations.single.$2, isEmpty);
        // A new endpoint replaces the old pusher. A test gateway on the
        // homeserver's loopback interface may use plain HTTP.
        service.state = {
          'permission': 'allowed',
          'token': 'http://127.0.0.1:9/up/next',
          'gateway': 'http://127.0.0.1:9/_matrix/push/v1/notify',
        };
        await account.refresh();
        expect(backend.calls.skip(1), [
          ('https://push.example/up/endpoint', null),
          (
            'http://127.0.0.1:9/up/next',
            'http://127.0.0.1:9/_matrix/push/v1/notify',
          ),
        ]);
      },
    );
  });
}
