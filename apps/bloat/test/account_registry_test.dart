import 'dart:convert';
import 'dart:io';

import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_history_archive.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/platform/account_registry.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/secure_storage.dart';

StoredAccount account(String id, String user, {String token = 'initial'}) =>
    StoredAccount(
      storeId: id * 32,
      storeSecret: id * 64,
      homeserver: 'https://matrix.invalid/',
      userId: '@$user:matrix.invalid',
      deviceId: 'device-$user',
      sessionJson: jsonEncode({
        'access_token': token,
        'user_id': '@$user:matrix.invalid',
      }),
    );

class _AvailabilityProbe {
  _AvailabilityProbe(Map<String, String> saved) : values = Map.of(saved);

  static const namespace = 'registry-probe-test';
  final Map<String, String> values;
  final calls = <(String, String)>[];
  Object? writeError, readError, deleteError;
  bool missingRead = false;
  late final registry = AccountRegistry(
    namespace: namespace,
    storage: CallbackSecureAppStorage(_handle),
  );

  Future<String?> _handle(String method, String key, String? value) async {
    if (method == 'read' && !key.startsWith('$namespace.storage-check.')) {
      return values[key];
    }
    calls.add((method, key));
    switch (method) {
      case 'write':
        if (writeError case final error?) throw error;
        values[key] = value!;
        return null;
      case 'read':
        if (readError case final error?) throw error;
        return missingRead ? null : values[key];
      case 'delete':
        if (deleteError case final error?) throw error;
        values.remove(key);
        return null;
      default:
        throw StateError('Unexpected probe operation');
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const namespace = 'registry-test';
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const windows = MethodChannel('dev.slopbot.desktop_services/methods');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final alice = account('a', 'alice'), bob = account('b', 'bob');
  late Map<String, String> values;
  var mutation = 0, failAt = 0;
  var failAfterCommit = false;

  Future<String?> handler(String method, String key, String? value) async {
    if (method == 'read') return values[key];
    mutation++;
    final fail = mutation == failAt;
    if (fail && !failAfterCommit) throw PlatformException(code: 'fixture');
    switch (method) {
      case 'write':
        values[key] = value!;
      case 'delete':
        values.remove(key);
      default:
        throw StateError('Unexpected secure-storage operation');
    }
    if (fail) throw PlatformException(code: 'fixture');
    return null;
  }

  final registry = AccountRegistry(
    namespace: namespace,
    storage: CallbackSecureAppStorage(handler, keyNames: () => values.keys),
  );
  test(
    'discover readable archives alongside a damaged older record and retry',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'bloat-archive-discovery-',
      );
      addTearDown(() => root.delete(recursive: true));
      final store = Directory('${root.path}/accounts/${bob.storeId}');
      await store.create(recursive: true);
      await Directory('${root.path}/accounts/${alice.storeId}').create();
      final brokenKey = '$namespace.archived-store.${alice.storeId}';
      values[brokenKey] = '{';
      await registry.vaultForAccount(bob.storeId).preserveStoreKey(bob);
      final found = await loadHistoryArchives(
        registry: registry,
        storageRoot: root.path,
      );
      expect(found.unreadable, 1);
      expect(found.entries.single.deviceId, bob.deviceId);
      final reader = found.entries.single;
      addTearDown(reader.dispose);
      await store.delete();
      await expectLater(
        reader.searchCachedMessages('history'),
        emitsError(
          isA<ChatFailure>().having(
            (e) => e.message,
            'error',
            contains('local files'),
          ),
        ),
      );
      await store.create();
      values.remove('$namespace.archived-store.${bob.storeId}');
      await expectLater(
        reader.searchCachedMessages('history'),
        emitsError(
          isA<ChatFailure>().having(
            (e) => e.message,
            'error',
            contains('secure key'),
          ),
        ),
      );
      values[brokenKey] = jsonEncode({
        'storeId': alice.storeId,
        'userId': alice.userId,
        'deviceId': alice.deviceId,
        'storeSecret': alice.storeSecret,
      });
      final recovered = await loadHistoryArchives(
        registry: registry,
        storageRoot: root.path,
      );
      expect(recovered.unreadable, 0);
      expect(
        recovered.entries.map((e) => e.storeId),
        unorderedEquals([alice.storeId, bob.storeId]),
      );
      for (final entry in recovered.entries) {
        entry.dispose();
      }
    },
  );
  test(
    'Windows archives open below the runner\'s extended-length account root',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'bloat-archive-windows-',
      );
      addTearDown(() => root.delete(recursive: true));
      final accounts = '${root.path}\\accounts';
      await Directory('$accounts\\${bob.storeId}').create(recursive: true);
      await registry.vaultForAccount(bob.storeId).preserveStoreKey(bob);
      // The runner returns PrivateDirectory("accounts"), which always carries
      // the \\?\ prefix. Under it Windows does not treat '/' as a separator.
      const desktop = MethodChannel('dev.slopbot.bloat/desktop');
      messenger.setMockMethodCallHandler(
        desktop,
        (call) async => call.method == 'accountDirectories'
            ? <String>['\\\\?\\$accounts']
            : null,
      );
      addTearDown(() => messenger.setMockMethodCallHandler(desktop, null));
      final opened = <String>[];
      final found = await loadHistoryArchives(
        registry: registry,
        open:
            ({
              required dataPath,
              required storeSecret,
              required userId,
              required deviceId,
            }) async {
              opened.add(dataPath);
              throw StateError('Opening is recorded only.');
            },
      );
      final reader = found.entries.single;
      addTearDown(reader.dispose);
      await expectLater(
        reader.searchCachedMessages('history'),
        emitsError(anything),
      );
      expect(opened, ['\\\\?\\$accounts\\${bob.storeId}']);
    },
    skip: !Platform.isWindows,
  );
  test(
    'archive catalog imports old sign-outs and excludes active devices',
    () async {
      await registry.register(alice);
      final a = registry.vaultForAccount(alice.storeId);
      await a.preserveStoreKey(alice);
      values['$namespace.archived-store.${bob.storeId}'] = jsonEncode({
        'storeId': bob.storeId,
        'storeSecret': bob.storeSecret,
        'userId': bob.userId,
        'deviceId': bob.deviceId,
      });
      final list = await registry.listArchives([alice.storeId, bob.storeId]);
      expect(list.entries.single.storeId, bob.storeId);
      expect(list.unreadable, 0);
      await a.delete();
      expect(
        (await registry.listArchives([])).entries.map((v) => v.storeId),
        unorderedEquals([alice.storeId, bob.storeId]),
      );
      expect(
        values['$namespace.archives.v1'],
        isNot(contains(alice.storeSecret)),
      );
      await a.deleteArchivedStoreKey(alice.storeId);
      expect(
        (await registry.listArchives([])).entries.single.storeId,
        bob.storeId,
      );
    },
  );

  SessionVault vault(StoredAccount value) =>
      registry.vaultForAccount(value.storeId);
  String credential(StoredAccount value) =>
      '$namespace.account.${value.storeId}.v1';
  Map<String, String> probeCanaries() => {
    '${_AvailabilityProbe.namespace}.account.${alice.storeId}.v1': alice
        .encode(),
    '${_AvailabilityProbe.namespace}.notifications.${alice.storeId}.v1':
        '{"enabled":true}',
  };

  setUp(() {
    values = {};
    mutation = failAt = 0;
    failAfterCommit = false;
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    messenger.setMockMethodCallHandler(
      channel,
      (_) async =>
          throw StateError('Unexpected legacy secure-storage provider'),
    );
    messenger.setMockMethodCallHandler(windows, (call) {
      final args = call.arguments as Map;
      return handler(
        call.method.replaceFirst('storage.', ''),
        args['key'] as String,
        args['value'] as String?,
      );
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(windows, null);
    debugDefaultTargetPlatformOverride = null;
  });

  for (final mismatch in [false, true]) {
    test(
      'availability probe cleans up after ${mismatch ? 'mismatched' : 'rejected'} read',
      () async {
        final saved = probeCanaries();
        final probe = _AvailabilityProbe(saved)
          ..missingRead = mismatch
          ..readError = mismatch
              ? null
              : PlatformException(code: 'fixture-read-failed');
        await expectLater(
          probe.registry.checkAvailable(),
          throwsA(
            isA<ChatFailure>()
                .having((error) => error.kind, 'kind', ChatFailureKind.storage)
                .having((error) => error.retryable, 'retryable', isTrue),
          ),
        );
        expect(probe.values, saved);
        expect(probe.calls.map((call) => call.$1), ['write', 'read', 'delete']);
        expect(probe.calls.map((call) => call.$2).toSet(), hasLength(1));
      },
    );
  }

  test(
    'availability probe verifies once and deletes only its own record',
    () async {
      final saved = probeCanaries();
      final probe = _AvailabilityProbe(saved);
      await probe.registry.checkAvailable();
      expect(probe.values, saved);
      expect(probe.calls.map((call) => call.$1), ['write', 'read', 'delete']);
      expect(probe.calls.map((call) => call.$2).toSet(), hasLength(1));
    },
  );

  test(
    'availability probe reports failed cleanup after a successful read',
    () async {
      final saved = probeCanaries();
      final probe = _AvailabilityProbe(saved)
        ..deleteError = PlatformException(code: 'fixture-delete-failed');
      await expectLater(
        probe.registry.checkAvailable(),
        throwsA(
          isA<ChatFailure>()
              .having((error) => error.kind, 'kind', ChatFailureKind.storage)
              .having((error) => error.retryable, 'retryable', isTrue),
        ),
      );
      expect(probe.calls.map((call) => call.$1), ['write', 'read', 'delete']);
      expect(probe.calls.map((call) => call.$2).toSet(), hasLength(1));
      final probeKey = probe.calls.first.$2;
      expect(probe.values[probeKey], isNotNull);
      expect(Map.of(probe.values)..remove(probeKey), saved);
    },
  );

  test(
    'availability probe preserves the read failure when cleanup also fails',
    () async {
      const primary = ChatFailure(
        'Synthetic verification failure',
        kind: ChatFailureKind.storage,
        retryable: true,
      );
      final saved = probeCanaries();
      final probe = _AvailabilityProbe(saved)
        ..readError = primary
        ..deleteError = PlatformException(code: 'fixture-delete-failed');
      await expectLater(
        probe.registry.checkAvailable(),
        throwsA(same(primary)),
      );
      expect(probe.calls.map((call) => call.$1), ['write', 'read', 'delete']);
      expect(probe.calls.map((call) => call.$2).toSet(), hasLength(1));
      final probeKey = probe.calls.first.$2;
      expect(probe.values[probeKey], isNotNull);
      expect(Map.of(probe.values)..remove(probeKey), saved);

      // A locked provider could not delete the earlier record. A later check
      // must still finish and clean up its own new record without hiding that.
      final afterFailure = Map.of(probe.values);
      probe.readError = probe.deleteError = null;
      probe.calls.clear();
      await probe.registry.checkAvailable();
      expect(probe.values, afterFailure);
      expect(probe.calls.map((call) => call.$1), ['write', 'read', 'delete']);
      expect(probe.calls.map((call) => call.$2).toSet(), hasLength(1));
      expect(probe.calls.first.$2, isNot(probeKey));
    },
  );

  test(
    'availability probe leaves existing records alone when its write fails',
    () async {
      final saved = probeCanaries();
      final probe = _AvailabilityProbe(saved)
        ..writeError = PlatformException(code: 'fixture-write-failed');
      await expectLater(
        probe.registry.checkAvailable(),
        throwsA(
          isA<ChatFailure>()
              .having((error) => error.kind, 'kind', ChatFailureKind.storage)
              .having((error) => error.retryable, 'retryable', isTrue),
        ),
      );
      expect(probe.calls.map((call) => call.$1), ['write']);
      expect(probe.values, saved);
    },
  );

  for (final after in [false, true]) {
    for (var step = 1; step <= 5; step++) {
      test(
        'legacy migration recovers mutation $step, committed=$after',
        () async {
          values['$namespace.account.v1'] = alice.encode();
          failAt = step;
          failAfterCommit = after;
          await expectLater(registry.list(), throwsA(isA<ChatFailure>()));
          failAt = 0;
          final restored = await registry.list();
          expect(restored.single.storeId, alice.storeId);
          expect((await vault(alice).read())?.encode(), alice.encode());
          expect(values.containsKey('$namespace.account.v1'), isFalse);
          expect(values.containsKey('$namespace.accounts.pending.v1'), isFalse);
          expect((await registry.list()).single.userId, alice.userId);
        },
      );
    }
  }

  test(
    'migration keeps newer scoped refresh when old legacy deletion failed',
    () async {
      values['$namespace.account.v1'] = alice.encode();
      await registry.list();
      final refreshed = account('a', 'alice', token: 'newer');
      await vault(alice).write(refreshed);
      values['$namespace.account.v1'] = alice.encode();
      await registry.list();
      expect((await vault(alice).read())?.sessionJson, refreshed.sessionJson);
    },
  );

  test(
    'concurrent registrations and refreshes keep independent credentials',
    () async {
      await Future.wait([registry.register(alice), registry.register(bob)]);
      for (var index = 0; index < 6; index++) {
        await Future.wait([
          vault(alice).write(account('a', 'alice', token: 'alice-$index')),
          vault(bob).write(account('b', 'bob', token: 'bob-$index')),
        ]);
      }
      expect((await vault(alice).read())?.sessionJson, contains('alice-5'));
      expect((await vault(bob).read())?.sessionJson, contains('bob-5'));
      expect((await registry.list()).map((e) => e.storeId), [
        alice.storeId,
        bob.storeId,
      ]);
      expect(values['$namespace.accounts.v1'], isNot(contains('access_token')));
      expect(values['$namespace.accounts.v1'], isNot(contains('storeSecret')));
    },
  );

  test(
    'duplicate authenticated user never mutates existing account or store',
    () async {
      await registry.register(alice);
      final before = Map.of(values);
      var persisting = false;
      await expectLater(
        registry.register(
          account('b', 'alice'),
          onPersisting: () => persisting = true,
        ),
        throwsA(isA<DuplicateAccountFailure>()),
      );
      expect(persisting, isFalse);
      expect(values, before);
      await expectLater(vault(alice).write(bob), throwsA(isA<ChatFailure>()));
      expect(values, before);
    },
  );

  for (final after in [false, true]) {
    for (var step = 1; step <= 4; step++) {
      test('registration recovers mutation $step, committed=$after', () async {
        await registry.register(alice);
        final original = values[credential(alice)];
        mutation = 0;
        failAt = step;
        failAfterCommit = after;
        var persisting = false;
        await expectLater(
          registry.register(bob, onPersisting: () => persisting = true),
          throwsA(isA<ChatFailure>()),
        );
        expect(
          persisting,
          isTrue,
          reason: 'A failing secure write may have committed',
        );
        failAt = 0;
        final entries = await registry.list();
        expect(values[credential(alice)], original);
        if (step == 1 && !after) {
          expect(entries, hasLength(1));
        } else {
          expect(entries, hasLength(2));
          expect((await vault(bob).read())?.encode(), bob.encode());
        }
        expect(values.containsKey('$namespace.accounts.pending.v1'), isFalse);
      });
    }
  }

  for (final after in [false, true]) {
    for (var step = 1; step <= 5; step++) {
      test(
        'logout recovers mutation $step, committed=$after without affecting other account',
        () async {
          await registry.register(alice);
          await registry.register(bob);
          await vault(alice).preserveStoreKey(alice);
          await registry.writeNotificationPreferences(
            alice.storeId,
            const NotificationPreferences(enabled: true),
          );
          final bobBefore = values[credential(bob)];
          mutation = 0;
          failAt = step;
          failAfterCommit = after;
          await expectLater(vault(alice).delete(), throwsA(isA<ChatFailure>()));
          failAt = 0;
          await vault(alice).delete();
          expect((await registry.list()).single.storeId, bob.storeId);
          expect(values[credential(bob)], bobBefore);
          expect(values.containsKey(credential(alice)), isFalse);
          expect(
            values['$namespace.archived-store.${alice.storeId}'],
            contains(alice.storeSecret),
          );
          expect(
            values['$namespace.archived-store.${alice.storeId}'],
            isNot(contains('access_token')),
          );
          expect(await vault(alice).read(), isNull);
          await expectLater(
            vault(alice).write(alice),
            throwsA(isA<ChatFailure>()),
          );
          expect(values.containsKey(credential(alice)), isFalse);
        },
      );
    }
  }

  test('notification preferences migrate once and cannot be overwritten by refresh', () async {
    await registry.register(alice);
    await registry.register(bob);
    const legacy = NotificationPreferences(
      enabled: true,
      previews: true,
      mentionsOnly: true,
    );
    expect(
      (await registry.readNotificationPreferences(
        alice.storeId,
        legacyPreferences: legacy,
      )).toMap(),
      legacy.toMap(),
    );
    const updated = NotificationPreferences(enabled: true, sound: false);
    await registry.writeNotificationPreferences(alice.storeId, updated);
    await vault(alice).write(account('a', 'alice', token: 'rotated'));
    expect(
      (await registry.readNotificationPreferences(
        alice.storeId,
        legacyPreferences: legacy,
      )).toMap(),
      updated.toMap(),
    );
    expect(
      (await registry.readNotificationPreferences(bob.storeId)).enabled,
      isTrue,
    );
    await vault(alice).delete();
    await expectLater(
      registry.writeNotificationPreferences(alice.storeId, legacy),
      throwsA(isA<ChatFailure>()),
    );
  });

  test('explicit removal detaches a damaged sign-in while preserving its protected record', () async {
    final first = await registry.register(alice);
    await registry.register(bob);
    values[credential(alice)] = 'old unreadable record';
    await expectLater(first.read(), throwsA(isA<DamagedAccountRecord>()));
    await NativeBackend.removeSavedSignIn(vault: first);
    expect((await registry.list()).map((a) => a.storeId), [bob.storeId]);
    expect(
      values['$namespace.damaged-account.${alice.storeId}.v1'],
      'old unreadable record',
    );
    final catalog = await registry.listArchives([]);
    expect(catalog.damaged, {alice.storeId});
    await registry.discardDamagedBackups(catalog.damaged);
    expect(values['$namespace.damaged-account.${alice.storeId}.v1'], isNull);
    expect((await registry.listArchives([alice.storeId])).damaged, isEmpty);
    await registry.register(account('c', 'alice'));
    expect(await registry.list(), hasLength(2));
  });

  test(
    'a damaged login and a legacy backup recover only archive fields',
    () async {
      await registry.register(alice);
      final data = jsonDecode(alice.encode()) as Map;
      data['version'] = 2;
      values[credential(alice)] = jsonEncode(data);
      await NativeBackend.removeSavedSignIn(vault: vault(alice));
      expect(
        (await vault(alice).readArchivedKey(alice.storeId))?.secret,
        alice.storeSecret,
      );
      expect(values['$namespace.damaged-account.${alice.storeId}.v1'], isNull);
      final bobBackup = '$namespace.damaged-account.${bob.storeId}.v1';
      values[bobBackup] = bob.encode();
      final catalog = await registry.listArchives([alice.storeId, bob.storeId]);
      expect(
        catalog.entries.map((e) => e.userId),
        unorderedEquals([alice.userId, bob.userId]),
      );
      expect(values[bobBackup], isNull);
      for (final value in [alice, bob]) {
        final archive = jsonDecode(
          values['$namespace.archived-store.${value.storeId}']!,
        ) as Map;
        expect(
          archive.keys,
          unorderedEquals(['storeId', 'storeSecret', 'userId', 'deviceId']),
        );
      }
    },
  );

  test(
    'an unrecognized account identity stays quarantined across archive reloads',
    () async {
      await registry.register(alice);
      final data = jsonDecode(alice.encode()) as Map;
      data['userId'] = bob.userId;
      values[credential(alice)] = jsonEncode(data);
      await NativeBackend.removeSavedSignIn(vault: vault(alice));
      final catalog = await registry.listArchives([alice.storeId]);
      expect(catalog.damaged, {alice.storeId});
      expect(catalog.entries, isEmpty);
      expect(await vault(alice).readArchivedKey(alice.storeId), isNull);
    },
  );

  test('a fresh iOS app container retires stale accounts and preserves an existing installation', () async {
    final app = await Directory.systemTemp.createTemp('bloat-install-');
    final reinstall = await Directory.systemTemp.createTemp('bloat-reinstall-');
    final upgraded = AccountRegistry(
      namespace: namespace,
      storage: registry.storage,
      iosInstallation: app,
    );
    final reinstalled = AccountRegistry(
      namespace: namespace,
      storage: registry.storage,
      iosInstallation: reinstall,
    );
    addTearDown(() => app.delete(recursive: true));
    addTearDown(() => reinstall.delete(recursive: true));
    await Directory('${app.path}/accounts/${alice.storeId}')
        .create(recursive: true);
    await registry.register(alice);
    await registry.writePushBinding(alice.storeId, (
      appId: 'test',
      key: 'old-token',
    ));
    expect((await upgraded.list()).single.userId, alice.userId);
    expect((await upgraded.list()).single.userId, alice.userId);
    final orphan = '$namespace.damaged-account.${'d' * 32}.v1';
    values[orphan] = 'legacy backup';
    final orphanSession = credential(bob);
    values[orphanSession] = bob.encode();
    values['another-app-entry'] = 'preserved';
    final archive = account('e', 'older');
    await registry.vaultForAccount(archive.storeId).preserveStoreKey(archive);
    expect((await reinstalled.listArchives([])).entries, isEmpty);
    expect(await reinstalled.list(), isEmpty);
    expect(values.containsKey(orphan), isFalse);
    expect(values.containsKey(orphanSession), isFalse);
    expect(values.containsKey('another-app-entry'), isTrue);
    expect(values[credential(alice)], isNull);
    expect(await registry.readPushBinding(alice.storeId), isNull);
    final fresh = account('c', 'alice');
    await registry.register(fresh);
    await registry.register(bob);
    final calls = <String>[];
    await registry.retirePushers(bob.storeId, (_, key) async => calls.add(key));
    expect(calls, isEmpty);
    await expectLater(
      registry.retirePushers(
        fresh.storeId,
        (_, _) async => throw StateError('offline'),
      ),
      throwsStateError,
    );
    await registry.retirePushers(
      fresh.storeId,
      (_, key) async => calls.add(key),
    );
    await registry.retirePushers(
      fresh.storeId,
      (_, key) async => calls.add(key),
    );
    expect(calls, ['old-token']);
    expect(values['$namespace.retired-pushers.v1'], isNull);
  });

  test('Windows registry uses only the private OS vault', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    const registry = AccountRegistry(namespace: namespace);
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => throw StateError('Wrong provider'),
    );
    await registry.register(alice);
    final vault = registry.vaultForAccount(alice.storeId);
    expect((await vault.read())?.deviceId, alice.deviceId);
    await vault.delete();
    expect(await registry.list(), isEmpty);
  });

  test(
    'corrupt catalog and mismatched account binding preserve stored bytes',
    () async {
      await registry.register(alice);
      values[credential(alice)] = bob.encode();
      var before = Map.of(values);
      await expectLater(vault(alice).read(), throwsA(isA<ChatFailure>()));
      expect(values, before);
      values['$namespace.accounts.v1'] = 'invalid';
      before = Map.of(values);
      await expectLater(registry.list(), throwsA(isA<ChatFailure>()));
      expect(values, before);
    },
  );
}
