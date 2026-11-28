import 'dart:convert';

import 'package:bloat/platform/account_registry.dart';
import 'package:bloat/platform/app_preferences.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:bloat/platform/secure_app_storage.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:desktop_services/desktop_services.dart' as os;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/secure_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const native = MethodChannel('dev.slopbot.desktop_services/methods');
  const legacy = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Map<String, Map<String, String>> scopes;
  late List<MethodCall> calls;
  var legacyCalls = 0;
  bool fail = false;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    scopes = {};
    calls = [];
    legacyCalls = 0;
    fail = false;
    messenger.setMockMethodCallHandler(native, (call) async {
      calls.add(call);
      if (fail) {
        throw PlatformException(
          code: 'failed',
          message: 'Synthetic vault unavailable',
        );
      }
      final args = call.arguments as Map;
      final values = scopes.putIfAbsent(
        args['scope'] as String? ?? 'windows',
        () => {},
      );
      final key = args['key'] as String;
      return switch (call.method) {
        'storage.read' => values[key],
        'storage.write' => values[key] = args['value'] as String,
        'storage.delete' => values.remove(key),
        _ => throw StateError('Unexpected storage method'),
      };
    });
    messenger.setMockMethodCallHandler(legacy, (_) async {
      legacyCalls++;
      return 'Existing per-item records must never be imported';
    });
  });
  tearDown(() {
    expect(legacyCalls, 0);
    messenger.setMockMethodCallHandler(native, null);
    messenger.setMockMethodCallHandler(legacy, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test('recreated vaults retain their failed-opening recovery owner', () {
    const first = AccountRegistry();
    final pendingScopes = <Object>{(first.namespace, first.storage)};
    final reopened = AccountRegistry();
    final vault = reopened.vaultForAccount('a' * 32);
    expect(pendingScopes, contains((reopened.namespace, reopened.storage)));
    expect(pendingScopes, contains((vault.namespace, vault.storage)));
    expect(const SessionVault().storage, same(const SessionVault().storage));
    const fixture = AccountRegistry(namespace: 'fixture');
    expect(
      pendingScopes,
      isNot(contains((fixture.namespace, fixture.storage))),
    );
    final injected = CallbackSecureAppStorage((_, _, _) => null);
    final isolated = AccountRegistry(storage: injected);
    expect(isolated.storage, same(injected));
    expect(
      pendingScopes,
      isNot(contains((isolated.namespace, isolated.storage))),
    );
  });

  test(
    'accounts, sessions, notification settings and appearance share one scope',
    () async {
      const registry = AccountRegistry();
      final account = StoredAccount(
        storeId: 'a' * 32,
        storeSecret: 'b' * 64,
        homeserver: 'https://matrix.invalid',
        userId: '@alice:matrix.invalid',
        deviceId: 'synthetic-device',
        sessionJson: 'synthetic-session',
      );
      final vault = await registry.register(account);
      await registry.writeNotificationPreferences(
        account.storeId,
        const NotificationPreferences(enabled: true),
      );
      await const AppPreferencesStore().write(
        const AppPreferences(sidebarWidth: 300),
      );
      expect(scopes.keys, ['bloat']);
      expect(
        scopes['bloat']!.keys,
        containsAll([
          'bloat.accounts.v1',
          'bloat.account.${account.storeId}.v1',
          'bloat.notifications.${account.storeId}.v1',
          'bloat.preferences.v1',
        ]),
      );
      expect(
        (await SessionVault.forAccount(account.storeId).read())!.encode(),
        account.encode(),
      );
      expect((await const AppPreferencesStore().read())!.sidebarWidth, 300);
      expect(
        (await const AccountRegistry().readNotificationPreferences(
          account.storeId,
        )).enabled,
        isTrue,
      );
      await vault.delete();
      expect(await vault.read(), isNull);
      expect((await const AppPreferencesStore().read())!.sidebarWidth, 300);
    },
  );

  test('fixture namespaces never share the normal protected item', () async {
    const normal = SecureAppStorage();
    const fixture = SecureAppStorage(namespace: 'bloat.fixture.synthetic');
    await normal.write('same-key', 'normal');
    await fixture.write('same-key', 'fixture');
    await const AppPreferencesStore(namespace: 'bloat.fixture.synthetic')
        .write(const AppPreferences(sidebarWidth: 280));
    expect(await normal.read('same-key'), 'normal');
    expect(await fixture.read('same-key'), 'fixture');
    expect(scopes.keys, ['bloat', 'bloat.fixture.synthetic']);
    await fixture.delete('same-key');
    expect(await normal.read('same-key'), 'normal');
  });

  test(
    'signed-out fixture retains its archive in the owning vault scope',
    () async {
      const vault = SessionVault(namespace: 'bloat.macos-quit.synthetic');
      const normal = SecureAppStorage();
      await normal.write('unrelated-record', 'unrelated-value');
      final account = StoredAccount(
        storeId: 'c' * 32,
        storeSecret: 'd' * 64,
        homeserver: 'https://matrix.invalid',
        userId: '@fixture:matrix.invalid',
        deviceId: 'fixture-device',
        sessionJson: 'fixture-session-token',
      );
      await vault.write(account);
      await vault.preserveStoreKey(account);
      await vault.delete();
      expect(await vault.read(), isNull);
      final archiveKey = '${vault.namespace}.archived-store.${account.storeId}';
      final archived = await vault.storage.read(archiveKey);
      expect(jsonDecode(archived!), {
        'storeId': account.storeId,
        'storeSecret': account.storeSecret,
        'userId': account.userId,
        'deviceId': account.deviceId,
      });
      expect(archived, isNot(contains(account.sessionJson)));
      expect(await normal.read(archiveKey), isNull);
      await vault.deleteArchivedStoreKey(account.storeId);
      expect(await vault.storage.read(archiveKey), isNull);
      expect(await normal.read('unrelated-record'), 'unrelated-value');
      expect(legacyCalls, 0);
    },
  );

  test(
    'empty or unavailable native storage never reads old per-item credentials',
    () async {
      const storage = SecureAppStorage();
      expect(await storage.read('bloat.account.v1'), isNull);
      await storage.write('record', 'preserved');
      fail = true;
      await expectLater(
        storage.read('record'),
        throwsA(isA<os.DesktopException>()),
      );
      await expectLater(
        storage.write('record', 'replacement'),
        throwsA(isA<os.DesktopException>()),
      );
      await expectLater(
        storage.delete('record'),
        throwsA(isA<os.DesktopException>()),
      );
      fail = false;
      expect(await const SecureAppStorage().read('record'), 'preserved');
    },
  );

  test(
    'Windows continues using its existing unscoped protected store',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      const storage = SecureAppStorage(namespace: 'windows-test');
      await storage.write('key', 'value');
      expect(await storage.read('key'), 'value');
      await storage.delete('key');
      expect(
        calls.every((call) => !(call.arguments as Map).containsKey('scope')),
        isTrue,
      );
      expect(scopes['windows'], isEmpty);
      expect(
        () => const os.DesktopServices().storage.read(
          'key',
          scope: 'unsupported',
        ),
        throwsA(
          isA<os.DesktopException>().having(
            (e) => e.code,
            'code',
            os.DesktopErrorCode.unsupported,
          ),
        ),
      );
    },
  );

  for (final platform in [TargetPlatform.linux, TargetPlatform.android]) {
    test(
      '${platform.name} uses the unscoped desktop store instead of flutter_secure_storage',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        final storage = SecureAppStorage(namespace: '${platform.name}-test');
        expect(await storage.read('key'), isNull);
        await storage.write('key', 'value');
        expect(await storage.read('key'), 'value');
        await storage.delete('key');
        expect(await storage.read('key'), isNull);
        expect(calls.map((call) => call.method), [
          'storage.read',
          'storage.write',
          'storage.read',
          'storage.delete',
          'storage.read',
        ]);
        expect(
          calls.every((call) => !(call.arguments as Map).containsKey('scope')),
          isTrue,
        );
        fail = true;
        await expectLater(
          storage.read('key'),
          throwsA(isA<os.DesktopException>()),
        );
      },
    );
  }
}
