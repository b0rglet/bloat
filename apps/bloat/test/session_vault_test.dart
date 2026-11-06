import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/platform/session_vault.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const vault = SessionVault(namespace: 'vault-test');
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
  setUp(() {
    values = {};
    calls = [];
    failingMethod = null;
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      final key = args['key'] as String;
      calls.add((call.method, key));
      if (call.method == failingMethod) {
        throw PlatformException(
          code: 'syntheticLocked',
          message: 'Private native diagnostic',
          details: account.sessionJson,
        );
      }
      switch (call.method) {
        case 'read':
          return values[key];
        case 'write':
          values[key] = args['value'] as String;
        case 'delete':
          values.remove(key);
        default:
          throw StateError('Unexpected secure-storage operation');
      }
      return null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  Matcher storageFailure(String message) => isA<ChatFailure>()
      .having((error) => error.kind, 'kind', ChatFailureKind.storage)
      .having((error) => error.retryable, 'retryable', isTrue)
      .having((error) => error.message, 'safe actionable message', message);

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

  for (final (name, key, remove, message) in [
    (
      'saved sign-in',
      accountKey,
      vault.delete,
      'Could not remove the saved sign-in from secure storage. Check your system keychain and try again.',
    ),
    (
      'archived store key',
      archiveKey,
      () => vault.deleteArchivedStoreKey(account.storeId),
      'Could not remove the saved local encryption key. Check your system keychain and try again.',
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
      expect(calls, [('read', key), ('read', key)]);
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
            'Could not preserve the local encryption key. Check your system keychain before signing out.',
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
    'unvalidated Windows storage never reaches the destructive dependency',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      values[accountKey] = account.encode();
      values[archiveKey] = 'synthetic-archive';
      final before = Map.of(values);
      for (final operation in <Future<Object?> Function()>[
        vault.read,
        vault.checkAvailable,
        () => vault.write(account),
        vault.delete,
        () => vault.preserveStoreKey(account),
        () => vault.deleteArchivedStoreKey(account.storeId),
      ]) {
        await expectLater(
          operation(),
          throwsA(
            isA<ChatFailure>()
                .having((e) => e.kind, 'kind', ChatFailureKind.storage)
                .having((e) => e.message, 'message', contains('not enabled')),
          ),
        );
      }
      expect(calls, isEmpty);
      expect(values, before);
    },
  );
}
