import 'dart:io';

import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/platform/account_registry.dart';
import 'package:bloat/platform/secure_app_storage.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter_test/flutter_test.dart';

class MemoryStorage extends SecureAppStorage {
  final values = <String, String>{};
  String? failWrite;
  String? failDelete;

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    if (key == failWrite) throw StateError('fixture write failure');
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    if (key == failDelete) throw StateError('fixture delete failure');
    values.remove(key);
  }
}

StoredAccount account(String id, String user) => StoredAccount(
  storeId: id * 32,
  storeSecret: id * 64,
  homeserver: 'https://matrix.invalid',
  userId: '@$user:matrix.invalid',
  deviceId: 'device-$user',
  // Cleanup must finish without attempting to initialize or restore the SDK.
  sessionJson: 'not a native session',
);

void main() {
  final alice = account('a', 'alice'), bob = account('b', 'bob');
  late Directory directory;
  late MemoryStorage storage;
  late AccountRegistry registry;
  late SessionVault vault;
  late File intent, history;
  const namespace = 'remove-sign-in-test';
  String archive(StoredAccount account) =>
      '$namespace.archived-store.${account.storeId}';

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('bloat-remove-sign-in-');
    storage = MemoryStorage();
    registry = AccountRegistry(namespace: namespace, storage: storage);
    vault = await registry.register(alice);
    await registry.register(bob);
    final path = '${directory.path}/accounts/${alice.storeId}';
    intent = File('$path/remove-sign-in.intent.v1');
    history = File('$path/workspace.v1.enc');
    await history.parent.create(recursive: true);
    await history.writeAsBytes([1, 2, 3]);
  });
  tearDown(() async => directory.delete(recursive: true));

  test(
    'local removal keeps history and only archives the owning key',
    () async {
      await NativeBackend.removeSavedSignIn(
        vault: vault,
        storageRoot: directory.path,
      );
      expect(await vault.read(), isNull);
      expect((await registry.list()).single.storeId, bob.storeId);
      expect(
        (await registry.vaultForAccount(bob.storeId).read())?.encode(),
        bob.encode(),
      );
      expect(storage.values[archive(alice)], contains(alice.storeSecret));
      expect(storage.values[archive(alice)], isNot(contains('sessionJson')));
      expect(await history.readAsBytes(), [1, 2, 3]);
      expect(await intent.exists(), isFalse);
      expect(
        await File('${history.parent.path}/logout.intent.v1').exists(),
        isFalse,
      );
    },
  );

  test(
    'archive failure leaves durable intent and restore retries locally',
    () async {
      storage.failWrite = archive(alice);
      await expectLater(
        NativeBackend.removeSavedSignIn(
          vault: vault,
          storageRoot: directory.path,
        ),
        throwsA(
          isA<ChatFailure>().having((e) => e.retryable, 'retryable', true),
        ),
      );
      expect(await intent.readAsString(), 'pending\n');
      expect((await vault.read())?.encode(), alice.encode());
      await expectLater(
        NativeBackend.restore(vault: vault, storageRoot: directory.path),
        throwsA(
          isA<ChatFailure>().having(
            (e) => e.kind,
            'kind',
            ChatFailureKind.storage,
          ),
        ),
      );
      storage.failWrite = null;
      expect(
        await NativeBackend.restore(vault: vault, storageRoot: directory.path),
        isNull,
      );
      expect(await vault.read(), isNull);
      expect(await intent.exists(), isFalse);
      expect(await history.readAsBytes(), [1, 2, 3]);
      expect((await registry.list()).single.storeId, bob.storeId);
    },
  );

  test(
    'interrupted credential removal recovers without restoring native session',
    () async {
      final key = '$namespace.account.${alice.storeId}.v1';
      storage.failDelete = key;
      await expectLater(
        NativeBackend.removeSavedSignIn(
          vault: vault,
          storageRoot: directory.path,
        ),
        throwsA(isA<ChatFailure>()),
      );
      expect(await intent.exists(), isTrue);
      expect(storage.values[key], alice.encode());
      expect(storage.values[archive(alice)], isNotNull);
      storage.failDelete = null;
      expect(
        await NativeBackend.restore(vault: vault, storageRoot: directory.path),
        isNull,
      );
      expect(await vault.read(), isNull);
      expect((await registry.list()).single.storeId, bob.storeId);
      expect(await history.readAsBytes(), [1, 2, 3]);
    },
  );

  test(
    'intent write failure preserves the last active credential and history',
    () async {
      // A directory at the marker path causes the durable write to fail.
      await Directory(intent.path).create();
      await expectLater(
        NativeBackend.removeSavedSignIn(
          vault: vault,
          storageRoot: directory.path,
        ),
        throwsA(
          isA<ChatFailure>().having(
            (e) => e.kind,
            'kind',
            ChatFailureKind.storage,
          ),
        ),
      );
      expect((await vault.read())?.encode(), alice.encode());
      expect(storage.values[archive(alice)], isNull);
      expect(await history.readAsBytes(), [1, 2, 3]);
    },
  );
}
