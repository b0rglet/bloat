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
  _Push({super.gateway = 'https://push.example/_matrix/push/v1/notify'});
  var state = <Object?, Object?>{'permission': 'allowed', 'token': 'first'};
  final requests = <bool>[];
  final clears = <String>[];
  @override
  Future<void> clear(String id) async => clears.add(id);
  @override
  Future<Map<Object?, Object?>> registration(bool request) async {
    requests.add(request);
    return state;
  }
}

class _Backend implements MobilePushBackend {
  final calls = <(String, String?)>[];
  bool fail = false;
  @override
  Future<void> configurePush(String appId, String key, String? gateway) async {
    calls.add((key, gateway));
    if (fail) throw StateError('offline');
  }
}

void main() {
  const id = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  TestWidgetsFlutterBinding.ensureInitialized();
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
}
