import 'dart:async';

import 'package:bloat/core/failed_account_opening.dart';
import 'package:bloat/platform/account_registry.dart';
import 'package:bloat/platform/secure_app_storage.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter_test/flutter_test.dart';

StoredAccount record(String token, {String id = 'a'}) => StoredAccount(
  storeId: id * 32,
  storeSecret: id * 64,
  homeserver: 'https://matrix.invalid/',
  userId: '@$id:matrix.invalid',
  deviceId: 'device-$id',
  sessionJson: token,
);

class OpeningVault extends SessionVault {
  OpeningVault(this.saved);
  StoredAccount? saved, archived;
  bool failRead = false, failWrite = false, failAfterWrite = false;
  bool failArchive = false;
  int writes = 0;
  @override
  Future<StoredAccount?> read() async {
    if (failRead) throw StateError('fixture read failure');
    return saved;
  }

  @override
  Future<void> write(StoredAccount value) async {
    writes++;
    if (failWrite) throw StateError('fixture write failure');
    saved = value;
    if (failAfterWrite) throw StateError('fixture acknowledgement failure');
  }

  @override
  Future<void> preserveStoreKey(StoredAccount value) async {
    if (failArchive) throw StateError('fixture archival failure');
    archived = value;
  }

  @override
  Future<void> delete() async => saved = null;
}

class OpeningSession implements FailedOpeningSession {
  OpeningSession(this.finalRecord);
  final StoredAccount finalRecord;
  bool failShutdown = false, failSnapshot = false, failDispose = false;
  bool stopped = false;
  int stops = 0, snapshots = 0, disposals = 0, logouts = 0;
  Completer<void>? stopGate;
  @override
  Future<void> shutdown() async {
    stops++;
    await stopGate?.future;
    if (failShutdown) throw StateError('fixture shutdown failure');
    stopped = true;
  }

  @override
  Future<StoredAccount> sessionRecord() async {
    expect(
      stopped,
      isTrue,
      reason: 'Snapshot must follow the SDK refresh seal',
    );
    expect(disposals, 0);
    snapshots++;
    if (failSnapshot) throw StateError('fixture snapshot failure');
    return finalRecord;
  }

  @override
  Future<void> logout() async => logouts++;
  @override
  void dispose() {
    expect(stopped, isTrue);
    if (failDispose) throw StateError('fixture disposal failure');
    disposals++;
  }
}

class OpeningStorage extends SecureAppStorage {
  final records = <String, String>{};
  String? failWriteKey;
  bool failAfterWrite = false;
  @override
  Future<String?> read(String key) async => records[key];
  @override
  Future<void> write(String key, String value) async {
    final fail = key == failWriteKey;
    if (fail && !failAfterWrite) throw StateError('fixture journal failure');
    records[key] = value;
    if (fail) throw StateError('fixture journal acknowledgement failure');
  }

  @override
  Future<void> delete(String key) async => records.remove(key);
}

void main() {
  test(
    'failed acquisition checkpoints the post-shutdown rotated session',
    () async {
      final initial = record('original'), rotated = record('rotated');
      final vault = OpeningVault(initial);
      final session = OpeningSession(rotated);
      final cleanup = FailedAccountOpening(
        account: initial,
        session: session,
        vault: vault,
      );
      await cleanup.run();
      await cleanup.run();
      expect(vault.saved?.sessionJson, 'rotated');
      expect(vault.writes, 1);
      expect(session.stops, 1);
      expect(session.snapshots, 1);
      expect(session.disposals, 1);
      expect(session.logouts, 0);
    },
  );

  test('unchanged records do not write or replace the saved object', () async {
    final initial = record('same');
    final vault = OpeningVault(initial);
    await FailedAccountOpening(
      account: initial,
      session: OpeningSession(record('same')),
      vault: vault,
    ).run();
    expect(vault.saved, same(initial));
    expect(vault.writes, 0);
  });

  for (final after in [false, true]) {
    test('failed secure save retains one owner, committed=$after', () async {
      final initial = record('original');
      final vault = OpeningVault(initial)
        ..failWrite = !after
        ..failAfterWrite = after;
      final session = OpeningSession(record('rotated'));
      final owners = FailedAccountOpenings();
      final key = (scope: Object(), path: '/fixture/account');
      await expectLater(
        owners.retainAndFinish(
          key,
          FailedAccountOpening(
            account: initial,
            session: session,
            vault: vault,
          ),
        ),
        throwsStateError,
      );
      expect(owners.hasScope(key.scope), isTrue);
      expect(session.disposals, 0);
      vault.failWrite = vault.failAfterWrite = false;
      expect(await owners.retry(key), isTrue);
      expect(await owners.retry(key), isFalse);
      expect(vault.saved?.sessionJson, 'rotated');
      expect(vault.writes, after ? 1 : 2);
      expect(session.stops, 1);
      expect(session.snapshots, 1);
      expect(session.disposals, 1);
    });
  }

  for (final failure in ['read', 'shutdown', 'snapshot', 'dispose']) {
    test(
      '$failure failure preserves retryable acquisition ownership',
      () async {
        final initial = record('original');
        final vault = OpeningVault(initial)..failRead = failure == 'read';
        final session = OpeningSession(record('rotated'))
          ..failShutdown = failure == 'shutdown'
          ..failSnapshot = failure == 'snapshot'
          ..failDispose = failure == 'dispose';
        final cleanup = FailedAccountOpening(
          account: initial,
          session: session,
          vault: vault,
        );
        await expectLater(cleanup.run(), throwsStateError);
        expect(session.disposals, 0);
        vault.failRead = false;
        session.failShutdown = session.failSnapshot = session.failDispose =
            false;
        await cleanup.run();
        expect(vault.saved?.sessionJson, 'rotated');
        expect(vault.writes, 1);
        expect(session.disposals, 1);
      },
    );
  }

  test(
    'concurrent cleanup requests share the same barrier and write',
    () async {
      final initial = record('original');
      final gate = Completer<void>();
      final session = OpeningSession(record('rotated'))..stopGate = gate;
      final vault = OpeningVault(initial);
      final cleanup = FailedAccountOpening(
        account: initial,
        session: session,
        vault: vault,
      );
      final first = cleanup.run(), second = cleanup.run();
      expect(identical(first, second), isTrue);
      gate.complete();
      await first;
      expect(vault.writes, 1);
      expect(session.stops, 1);
      expect(session.disposals, 1);
    },
  );

  test(
    'separate vault identities at the same path do not share recovery',
    () async {
      final owners = FailedAccountOpenings();
      final initial = record('original');
      final firstVault = OpeningVault(initial)..failWrite = true;
      final firstSession = OpeningSession(record('first-rotation'));
      final firstKey = (scope: Object(), path: '/fixture/account');
      await expectLater(
        owners.retainAndFinish(
          firstKey,
          FailedAccountOpening(
            account: initial,
            session: firstSession,
            vault: firstVault,
          ),
        ),
        throwsStateError,
      );
      final secondVault = OpeningVault(initial);
      final secondSession = OpeningSession(record('second-rotation'));
      final secondKey = (scope: Object(), path: firstKey.path);
      await owners.retainAndFinish(
        secondKey,
        FailedAccountOpening(
          account: initial,
          session: secondSession,
          vault: secondVault,
        ),
      );
      expect(secondVault.saved?.sessionJson, 'second-rotation');
      expect(firstSession.disposals, 0);
      firstVault.failWrite = false;
      await owners.retryScope(firstKey.scope);
      expect(firstVault.saved?.sessionJson, 'first-rotation');
      expect(firstSession.disposals, 1);
    },
  );

  test(
    'removed credential records are not recreated by delayed checkpoint',
    () async {
      final initial = record('original');
      final vault = OpeningVault(initial)..failWrite = true;
      final session = OpeningSession(record('rotated'));
      final cleanup = FailedAccountOpening(
        account: initial,
        session: session,
        vault: vault,
      );
      await expectLater(cleanup.run(), throwsStateError);
      await vault.delete();
      vault.failWrite = false;
      await cleanup.run();
      expect(vault.saved, isNull);
      expect(vault.writes, 1);
      expect(vault.archived?.storeSecret, initial.storeSecret);
      expect(session.disposals, 1);
    },
  );

  for (final after in [false, true]) {
    test('ambiguous registration is classified without upsert, committed=$after', () async {
      final storage = OpeningStorage();
      final registry = AccountRegistry(
        namespace: 'opening-$after',
        storage: storage,
      );
      final initial = record('original');
      storage.failWriteKey = '${registry.namespace}.accounts.pending.v1';
      storage.failAfterWrite = after;
      await expectLater(registry.register(initial), throwsA(anything));
      storage.failWriteKey = null;
      final vault = registry.vaultForAccount(initial.storeId);
      final session = OpeningSession(record('rotated'));
      await FailedAccountOpening(
        account: initial,
        session: session,
        vault: vault,
      ).run();
      expect((await registry.list()).length, after ? 1 : 0);
      expect((await vault.read())?.sessionJson, after ? 'rotated' : null);
      expect(session.logouts, after ? 0 : 1);
      expect(session.disposals, 1);
      expect(
        storage.records.containsKey(
          '${registry.namespace}.accounts.pending.v1',
        ),
        isFalse,
      );
      if (!after) {
        final archived = storage
            .records['${registry.namespace}.archived-store.${initial.storeId}'];
        expect(archived, contains(initial.storeSecret));
        expect(archived, isNot(contains('original')));
        expect(archived, isNot(contains('rotated')));
      }
    });
  }

  test(
    'archival failure keeps an unregistered owner until its key is safe',
    () async {
      final initial = record('original');
      final vault = OpeningVault(null)..failArchive = true;
      final session = OpeningSession(initial);
      final cleanup = FailedAccountOpening(
        account: initial,
        session: session,
        vault: vault,
      );
      await expectLater(cleanup.run(), throwsStateError);
      expect(session.disposals, 0);
      expect(session.logouts, 0);
      vault.failArchive = false;
      await cleanup.run();
      expect(vault.saved, isNull);
      expect(vault.archived, same(initial));
      expect(session.logouts, 1);
      expect(session.disposals, 1);
    },
  );
}
