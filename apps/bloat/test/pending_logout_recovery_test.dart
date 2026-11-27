import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat/core/account_lifecycle.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/core/pending_logout_recovery.dart';
import 'package:bloat/platform/logout_intent.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:flutter_test/flutter_test.dart';

import 'remove_saved_signin_test.dart' show MemoryStorage;

StoredAccount account(String token, {String id = 'a'}) => StoredAccount(
  storeId: id * 32,
  storeSecret: id * 64,
  homeserver: 'https://matrix.invalid',
  userId: '@$id:matrix.invalid',
  deviceId: 'device-$id',
  sessionJson: token,
);

class RecoveryVault extends SessionVault {
  RecoveryVault(this.saved);
  StoredAccount? saved, archived;
  bool failWrite = false;
  int writes = 0, deletes = 0;
  @override
  Future<StoredAccount?> read() async => saved;
  @override
  Future<void> write(StoredAccount value) async {
    writes++;
    if (failWrite) throw StateError('fixture secure-storage failure');
    saved = value;
  }

  @override
  Future<void> preserveStoreKey(StoredAccount value) async => archived = value;
  @override
  Future<void> delete() async {
    deletes++;
    saved = null;
  }
}

class RecoverySession implements LogoutRecoverySession {
  RecoverySession(this.record, {this.rotateAndFail = false});
  StoredAccount record;
  final bool rotateAndFail;
  int logoutCalls = 0, shutdownCalls = 0, disposals = 0;
  bool stopped = false;
  bool failShutdown = false, failSnapshot = false;
  Completer<void>? shutdownGate;
  String? finalToken;
  @override
  Future<void> logout() async {
    expect(stopped, isFalse);
    logoutCalls++;
    if (rotateAndFail) {
      record = account('rotated', id: record.storeId[0]);
      throw StateError('fixture logout network failure after token rotation');
    }
  }

  @override
  Future<void> shutdown() async {
    shutdownCalls++;
    await shutdownGate?.future;
    if (failShutdown) throw StateError('fixture shutdown failure');
    if (finalToken case final token?) {
      record = account(token, id: record.storeId[0]);
    }
    stopped = true;
  }

  @override
  Future<StoredAccount> sessionRecord() async {
    expect(
      stopped,
      isTrue,
      reason: 'Take the final snapshot after sealing refresh',
    );
    expect(disposals, 0);
    if (failSnapshot) throw StateError('fixture snapshot failure');
    return record;
  }

  @override
  void dispose() {
    expect(stopped, isTrue);
    disposals++;
  }
}

class RecoveryIntent extends LogoutIntent {
  RecoveryIntent(super.file);
  bool failRevoked = false;
  @override
  Future<void> revoked() async {
    if (failRevoked) throw StateError('fixture marker write failure');
    await super.revoked();
  }
}

void main() {
  test(
    'recording the same sign-out again preserves a completed revocation',
    () async {
      final directory = await Directory.systemTemp.createTemp('bloat-intent-');
      addTearDown(() => directory.delete(recursive: true));
      final intent = LogoutIntent(File('${directory.path}/logout.intent.v1'));
      await intent.begin();
      await intent.revoked();
      await intent.begin();
      expect(await intent.file.readAsString(), 'revoked\n');
    },
  );

  test(
    'offline sign-out reports the durable retry on the next launch',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final port = server.port;
      final root = await Directory.systemTemp.createTemp(
        'bloat-logout-offline-',
      );
      final vault = SessionVault(storage: MemoryStorage());
      NativeBackend? backend;
      try {
        server.listen((request) async {
          await request.drain<void>();
          final path = request.uri.path;
          final body = <String, Object>{};
          if (path.endsWith('/versions')) {
            body['versions'] = ['v1.15'];
          } else if (path.endsWith('/login')) {
            body.addAll({
              'user_id': '@me:localhost',
              'device_id': 'OFFLINE',
              'access_token': 'fixture',
            });
          } else {
            request.response.statusCode = HttpStatus.notFound;
            body['errcode'] = 'M_NOT_FOUND';
          }
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode(body));
          await request.response.close();
        });
        backend = await NativeBackend.login(
          homeserver: 'http://127.0.0.1:$port',
          username: 'me',
          password: 'fixture',
          storageRoot: root.path,
          vault: vault,
        );
        await server.close(force: true);
        ChatFailure? failure;
        try {
          await backend.logout();
        } on ChatFailure catch (error) {
          failure = error;
        }
        final intent = await root
            .list(recursive: true)
            // Windows lists paths with '\'; compare the name alone.
            .where((p) => p.uri.pathSegments.last == 'logout.intent.v1')
            .single;
        expect(await File(intent.path).readAsString(), 'pending\n');
        expect(await vault.read(), isNotNull);
        expect(failure?.message, contains('retry sign-out on the next launch'));
        expect(failure?.retryable, isTrue);
      } finally {
        await server.close(force: true);
        await backend?.shutdown();
        await root.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  late Directory directory;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('bloat-logout-recovery-');
  });
  tearDown(() async => directory.delete(recursive: true));

  test('failed resumed logout persists its rotation and retries with the latest session', () async {
    final initial = account('original');
    final vault = RecoveryVault(initial);
    final intent = LogoutIntent(File('${directory.path}/logout.intent.v1'));
    await intent.begin();
    final opened = <String>[];
    final sessions = <RecoverySession>[];
    final recovery = PendingLogoutRecovery(
      account: initial,
      vault: vault,
      intent: intent,
      openSession: (record) async {
        opened.add(record.sessionJson);
        final session = RecoverySession(
          record,
          rotateAndFail: sessions.isEmpty,
        );
        sessions.add(session);
        return session;
      },
    );
    LogoutCleanupFailure? failure;
    try {
      await recovery.run();
    } on LogoutCleanupFailure catch (error) {
      failure = error;
    }
    expect(failure, isNotNull);
    expect(vault.saved?.sessionJson, 'rotated');
    expect(await intent.file.readAsString(), 'pending\n');
    expect(sessions.single.disposals, 1);
    await failure!.retryCleanup!();
    expect(opened, ['original', 'rotated']);
    expect(sessions.map((session) => session.disposals), [1, 1]);
    expect(vault.saved, isNull);
    expect(vault.archived?.storeSecret, initial.storeSecret);
    expect(await intent.exists, isFalse);
  });

  test('secure-write failure retains the sealed owner while another account completes sign-out', () async {
    final initial = account('original');
    final vault = RecoveryVault(initial)..failWrite = true;
    final intent = LogoutIntent(File('${directory.path}/alice.intent'));
    await intent.begin();
    final opened = <String>[];
    final sessions = <RecoverySession>[];
    final recovery = PendingLogoutRecovery(
      account: initial,
      vault: vault,
      intent: intent,
      openSession: (record) async {
        opened.add(record.sessionJson);
        final session = RecoverySession(
          record,
          rotateAndFail: sessions.isEmpty,
        );
        if (sessions.isEmpty) session.finalToken = 'final-rotation';
        sessions.add(session);
        return session;
      },
    );
    await expectLater(recovery.run(), throwsA(isA<LogoutCleanupFailure>()));
    expect(vault.saved?.sessionJson, 'original');
    expect(vault.deletes, 0);
    expect(sessions.single.stopped, isTrue);
    expect(sessions.single.disposals, 0);
    await expectLater(recovery.run(), throwsA(isA<LogoutCleanupFailure>()));
    expect(opened, ['original']);
    expect(sessions.single.logoutCalls, 1);
    expect(sessions.single.shutdownCalls, 1);

    final other = account('other-account-token', id: 'b');
    final otherVault = RecoveryVault(other);
    final otherIntent = LogoutIntent(File('${directory.path}/bob.intent'));
    await otherIntent.begin();
    final otherSession = RecoverySession(other);
    await PendingLogoutRecovery(
      account: other,
      vault: otherVault,
      intent: otherIntent,
      openSession: (_) async => otherSession,
    ).run();
    expect(otherVault.saved, isNull);
    expect(otherVault.archived?.storeId, other.storeId);
    expect(otherSession.disposals, 1);
    expect(await otherIntent.exists, isFalse);
    expect(await intent.file.readAsString(), 'pending\n');
    expect(vault.saved?.sessionJson, 'original');

    vault.failWrite = false;
    await recovery.run();
    expect(opened, ['original', 'final-rotation']);
    expect(sessions.map((session) => session.disposals), [1, 1]);
    expect(vault.saved, isNull);
    expect(vault.archived?.storeId, initial.storeId);
    expect(await intent.exists, isFalse);
  });

  test('local removal checkpoints a retained recovery owner without a second logout', () async {
    final saved = account('original');
    final vault = RecoveryVault(saved)..failWrite = true;
    final intent = LogoutIntent(File('${directory.path}/logout.intent.v1'));
    await intent.begin();
    final session = RecoverySession(saved, rotateAndFail: true);
    final recovery = PendingLogoutRecovery(
      account: saved,
      vault: vault,
      intent: intent,
      openSession: (_) async => session,
    );
    late LogoutCleanupFailure failure;
    try {
      await recovery.run();
      fail('Revocation should fail against this fixture.');
    } on LogoutCleanupFailure catch (error) {
      failure = error;
    }
    expect(session.disposals, 0);
    vault.failWrite = false;
    await failure.prepareLocalRemoval!();
    expect(session.logoutCalls, 1);
    expect(session.disposals, 1);
    expect(vault.saved?.sessionJson, 'rotated');
  });

  for (final failure in ['shutdown', 'snapshot']) {
    test(
      'failed $failure preserves temporary ownership until its checkpoint succeeds',
      () async {
        final initial = account('original');
        final vault = RecoveryVault(initial);
        final intent = LogoutIntent(File('${directory.path}/logout.intent'));
        await intent.begin();
        final sessions = <RecoverySession>[];
        final opened = <String>[];
        final recovery = PendingLogoutRecovery(
          account: initial,
          vault: vault,
          intent: intent,
          openSession: (record) async {
            opened.add(record.sessionJson);
            final session = RecoverySession(
              record,
              rotateAndFail: sessions.isEmpty,
            );
            if (sessions.isEmpty) {
              session.failShutdown = failure == 'shutdown';
              session.failSnapshot = failure == 'snapshot';
            }
            sessions.add(session);
            return session;
          },
        );
        await expectLater(recovery.run(), throwsA(isA<LogoutCleanupFailure>()));
        expect(sessions.single.disposals, 0);
        expect(vault.saved?.sessionJson, 'original');
        expect(await intent.exists, isTrue);
        sessions.single.failShutdown = sessions.single.failSnapshot = false;
        await recovery.run();
        expect(opened, ['original', 'rotated']);
        expect(sessions.map((session) => session.disposals), [1, 1]);
        expect(vault.saved, isNull);
        expect(await intent.exists, isFalse);
      },
    );
  }

  test('successful revocation is not repeated after native or marker cleanup fails', () async {
    final initial = account('original');
    final vault = RecoveryVault(initial);
    final intent = RecoveryIntent(File('${directory.path}/logout.intent'))
      ..failRevoked = true;
    await intent.begin();
    final session = RecoverySession(initial)..failShutdown = true;
    var opens = 0;
    final recovery = PendingLogoutRecovery(
      account: initial,
      vault: vault,
      intent: intent,
      openSession: (_) async {
        opens++;
        return session;
      },
    );
    await expectLater(recovery.run(), throwsA(isA<LogoutCleanupFailure>()));
    expect(session.logoutCalls, 1);
    expect(session.disposals, 0);
    expect(vault.saved, same(initial));
    session.failShutdown = false;
    await expectLater(recovery.run(), throwsA(isA<LogoutCleanupFailure>()));
    expect(session.disposals, 1);
    expect(vault.saved, same(initial));
    intent.failRevoked = false;
    await recovery.run();
    await recovery.run();
    expect(opens, 1);
    expect(session.logoutCalls, 1);
    expect(session.disposals, 1);
    expect(vault.deletes, 1);
    expect(await intent.exists, isFalse);
  });

  test('concurrent retries share one owner and one checkpoint', () async {
    final initial = account('original');
    final vault = RecoveryVault(initial);
    final intent = LogoutIntent(File('${directory.path}/logout.intent'));
    await intent.begin();
    final gate = Completer<void>();
    final session = RecoverySession(initial, rotateAndFail: true)
      ..shutdownGate = gate;
    var opens = 0;
    final recovery = PendingLogoutRecovery(
      account: initial,
      vault: vault,
      intent: intent,
      openSession: (_) async {
        opens++;
        return session;
      },
    );
    final first = recovery.run(), second = recovery.run();
    expect(identical(first, second), isTrue);
    final assertion = expectLater(first, throwsA(isA<LogoutCleanupFailure>()));
    gate.complete();
    await assertion;
    expect(opens, 1);
    expect(session.shutdownCalls, 1);
    expect(session.disposals, 1);
    expect(vault.writes, 1);
    expect(vault.saved?.sessionJson, 'rotated');
  });
}
