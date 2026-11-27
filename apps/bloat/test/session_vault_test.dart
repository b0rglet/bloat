import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/platform/session_vault.dart';

import 'support/secure_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const windows = MethodChannel('dev.slopbot.desktop_services/methods');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const accountKey = 'vault-test.account.v1';
  final account = StoredAccount(
    storeId: 'a' * 32,
    storeSecret: 'b' * 64,
    homeserver: 'https://matrix.invalid',
    userId: '@alice:matrix.invalid',
    deviceId: 'SAVED_DEVICE',
    sessionJson:
        '{"device_id":"SAVED_DEVICE","access_token":"synthetic-token"}',
  );
  final archiveKey = 'vault-test.archived-store.${account.storeId}';
  late Map<String, String> values;
  late List<(String, String)> calls;
  String? failingMethod;
  final storage = CallbackSecureAppStorage((method, key, value) async {
    calls.add((method, key));
    if (method == failingMethod) {
      throw PlatformException(
        code: 'syntheticLocked',
        message: 'Private native diagnostic',
        details: account.sessionJson,
      );
    }
    switch (method) {
      case 'read':
        return values[key];
      case 'write':
        values[key] = value!;
      case 'delete':
        values.remove(key);
      default:
        throw StateError('Unexpected secure-storage operation');
    }
    return null;
  });
  final vault = SessionVault(namespace: 'vault-test', storage: storage);
  setUp(() {
    values = {};
    calls = [];
    failingMethod = null;
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    messenger.setMockMethodCallHandler(
      channel,
      (_) async =>
          throw StateError('Unexpected legacy secure-storage provider'),
    );
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(windows, null);
    debugDefaultTargetPlatformOverride = null;
  });

  Matcher storageFailure(String message) => isA<ChatFailure>()
      .having((error) => error.kind, 'kind', ChatFailureKind.storage)
      .having((error) => error.retryable, 'retryable', isTrue)
      .having((error) => error.message, 'safe actionable message', message);

  for (final (platform, recovery) in [
    (TargetPlatform.macOS, 'Unlock macOS Keychain'),
    (TargetPlatform.windows, 'Check your Windows sign-in and disk access'),
    (TargetPlatform.linux, 'Unlock your desktop credential store'),
  ]) {
    test('$platform vault read failure retains data and has relevant recovery', () async {
      debugDefaultTargetPlatformOverride = platform;
      values[accountKey] = account.encode();
      failingMethod = 'read';
      await expectLater(
        vault.read(),
        throwsA(
          storageFailure(
            'Could not read your saved account. Existing data was preserved. $recovery and retry.',
          ),
        ),
      );
      expect(values[accountKey], account.encode());
      failingMethod = null;
      expect((await vault.read())?.deviceId, account.deviceId);
    });
  }

  test(
    'restores a saved Keychain session without creating a new device',
    () async {
      values[accountKey] = account.encode();
      final restored = await vault.read();
      expect(restored?.storeId, account.storeId);
      expect(restored?.deviceId, account.deviceId);
      expect(restored?.storeSecret, account.storeSecret);
    },
  );

  for (final mismatch in [false, true]) {
    test(
      'failed storage probe removes its disposable record (mismatch: $mismatch)',
      () async {
        values[accountKey] = account.encode();
        final probeCalls = <String>[];
        final probeVault = SessionVault(
          namespace: 'vault-test',
          storage: CallbackSecureAppStorage((method, key, value) async {
            probeCalls.add(method);
            if (method == 'write') values[key] = value!;
            if (method == 'delete') values.remove(key);
            if (method == 'read') {
              if (mismatch) return 'incorrect probe value';
              throw PlatformException(code: 'syntheticLocked');
            }
            return null;
          }),
        );
        await expectLater(
          probeVault.checkAvailable(),
          throwsA(
            storageFailure(
              'Secure credential storage is unavailable. Unlock macOS Keychain before signing in.',
            ),
          ),
        );
        expect(probeCalls, ['write', 'read', 'delete']);
        expect(values, {accountKey: account.encode()});
      },
    );
  }

  test('a failed probe write does not delete an unowned record', () async {
    failingMethod = 'write';
    await expectLater(vault.checkAvailable(), throwsA(isA<ChatFailure>()));
    expect(calls.map((call) => call.$1), ['write']);
    expect(values, isEmpty);
  });

  test('a probe cleanup failure still reports unavailable storage', () async {
    failingMethod = 'delete';
    await expectLater(
      vault.checkAvailable(),
      throwsA(
        storageFailure(
          'Secure credential storage is unavailable. Unlock macOS Keychain before signing in.',
        ),
      ),
    );
    expect(calls.map((call) => call.$1), ['write', 'read', 'delete']);
  });

  for (final (name, key, remove, message) in [
    (
      'saved sign-in',
      accountKey,
      vault.delete,
      'Could not remove the saved sign-in from secure storage. Unlock macOS Keychain and retry.',
    ),
    (
      'archived store key',
      archiveKey,
      () => vault.deleteArchivedStoreKey(account.storeId),
      'Could not remove the saved local encryption key. Unlock macOS Keychain and retry.',
    ),
  ]) {
    for (final method in ['read', 'delete']) {
      test(
        '$name removal maps a platform $method failure and can retry',
        () async {
          values[accountKey] = account.encode();
          values[archiveKey] = 'existing archive';
          final before = Map.of(values);
          failingMethod = method;
          await expectLater(remove(), throwsA(storageFailure(message)));
          expect(values, before);
          expect(calls, [if (method == 'delete') ('read', key), (method, key)]);

          failingMethod = null;
          await remove();
          expect(values.containsKey(key), isFalse);
          expect(
            values.length,
            1,
            reason: 'The unrelated credential is retained.',
          );
        },
      );
    }
    test('$name removal skips deletion when the item is absent', () async {
      await remove();
      await remove();
      expect(calls.where((call) => call.$2 == key), [
        ('read', key),
        ('read', key),
      ]);
      expect(calls.every((call) => call.$1 == 'read'), isTrue);
    });
  }

  test(
    'archive write failure retains the active account and can retry',
    () async {
      values[accountKey] = account.encode();
      failingMethod = 'write';
      await expectLater(
        vault.preserveStoreKey(account),
        throwsA(
          storageFailure(
            'Could not preserve the local encryption key. Unlock macOS Keychain before signing out.',
          ),
        ),
      );
      expect(values, {accountKey: account.encode()});
      expect(calls, [('write', archiveKey)]);

      failingMethod = null;
      await vault.preserveStoreKey(account);
      expect(values[accountKey], account.encode());
      expect(jsonDecode(values[archiveKey]!), {
        'storeId': account.storeId,
        'storeSecret': account.storeSecret,
        'userId': account.userId,
        'deviceId': account.deviceId,
      }, reason: 'The archived store key must not retain a login token.');
    },
  );

  test(
    'invalid archived store ID is rejected before any storage call',
    () async {
      await expectLater(
        vault.deleteArchivedStoreKey('../../other-account'),
        throwsFormatException,
      );
      expect(calls, isEmpty);
    },
  );

  test('a malformed stored account cannot escape the account directory', () {
    expect(
      () => StoredAccount.decode(
        jsonEncode({'version': 1, 'storeId': '../../other-account'}),
      ),
      throwsA(isA<ChatFailure>()),
    );
    expect(() => StoredAccount.decode('not json'), throwsA(isA<ChatFailure>()));
  });

  test(
    'Windows credentials use the private vault and never the old dependency',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      const vault = SessionVault(namespace: 'vault-test');
      values[accountKey] = account.encode();
      values[archiveKey] = 'synthetic-archive';
      messenger.setMockMethodCallHandler(windows, (call) async {
        final args = call.arguments as Map;
        final key = args['key'] as String;
        switch (call.method) {
          case 'storage.read':
            return values[key];
          case 'storage.write':
            values[key] = args['value'] as String;
          case 'storage.delete':
            values.remove(key);
          default:
            throw StateError('Unexpected Windows storage method');
        }
        return null;
      });
      expect((await vault.read())?.deviceId, account.deviceId);
      await vault.checkAvailable();
      await vault.write(account);
      await vault.preserveStoreKey(account);
      expect(values[archiveKey], isNot(contains('access_token')));
      await vault.delete();
      expect(await vault.read(), isNull);
      expect(values.containsKey(archiveKey), isTrue);
      await vault.deleteArchivedStoreKey(account.storeId);
      expect(calls, isEmpty);
      expect(values, isEmpty);
    },
  );
  test('a Windows vault failure preserves records without fallback', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    const vault = SessionVault(namespace: 'vault-test');
    values[accountKey] = account.encode();
    // The legacy provider works here and serves the same records. A vault
    // that fell back to it would read the account and delete it.
    final legacy = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      legacy.add(call.method);
      final args = call.arguments as Map;
      final key = args['key'] as String?;
      switch (call.method) {
        case 'read':
          return values[key];
        case 'write':
          values[key!] = args['value'] as String;
        case 'delete':
          values.remove(key);
        case 'containsKey':
          return values.containsKey(key);
        case 'readAll':
          return Map<String, String>.of(values);
        case 'deleteAll':
          values.clear();
      }
      return null;
    });
    final native = <String>[];
    messenger.setMockMethodCallHandler(windows, (call) async {
      native.add(call.method);
      throw PlatformException(
        code: 'failed',
        message: 'synthetic native error',
      );
    });
    await expectLater(vault.read(), throwsA(isA<ChatFailure>()));
    await expectLater(vault.delete(), throwsA(isA<ChatFailure>()));
    expect(native, isNotEmpty);
    expect(native, isNot(contains('storage.write')));
    expect(legacy, isEmpty);
    expect(values, {accountKey: account.encode()});
  });
}
