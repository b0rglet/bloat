import 'package:bloat/core/mobile_push.dart';
import 'package:bloat/platform/account_registry.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/secure_storage.dart';

class _Push extends MobilePushService {
  _Push({super.gateway = 'https://push.example/_matrix/push/v1/notify'});
  var state = <Object?, Object?>{'permission': 'allowed', 'token': 'first'};
  final requests = <bool>[];
  @override
  Future<void> clear(String id) async {}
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
  late AccountRegistry registry;
  late _Backend backend;
  late _Push service;
  late MobilePushAccount account;

  setUp(() async {
    final data = <String, String>{};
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
