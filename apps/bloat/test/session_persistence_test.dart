import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/platform/session_persistence.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:bloat/core/models.dart';

StoredAccount account(String token) => StoredAccount(
  storeId: 'a' * 32,
  storeSecret: 'b' * 64,
  homeserver: 'https://example.test',
  userId: '@test:example.test',
  deviceId: 'DEVICE',
  sessionJson: token,
);

class TestVault extends SessionVault {
  final writes = <String>[];
  Completer<void>? gate;
  bool locked = false;
  @override
  Future<void> write(StoredAccount account) async {
    await gate?.future;
    if (locked) throw StateError('locked');
    writes.add(account.sessionJson);
  }
}

void main() {
  testWidgets('late failed close retains the latest token and retry path', (
    tester,
  ) async {
    final vault = TestVault();
    final writer = SessionPersistence(account('initial'), vault);
    await writer.flushChecked();
    vault.locked = true;
    writer.update(account('late rotation'));
    await tester.pump();
    await expectLater(writer.close(), throwsA(isA<ChatFailure>()));
    expect(writer.account.sessionJson, 'initial');
    expect(writer.warning.value, contains('Keychain'));
    vault.locked = false;
    writer.update(account('newest rotation'));
    await tester.pump(const Duration(seconds: 11));
    expect(writer.account.sessionJson, 'newest rotation');
    await writer.close();
    writer.update(account('after close'));
    expect(vault.writes.last, 'newest rotation');
  });
  test(
    'a slower old token write cannot overwrite the newest refresh',
    () async {
      final vault = TestVault()..gate = Completer<void>();
      final writer = SessionPersistence(account('initial'), vault);
      writer.update(account('first'));
      writer.update(account('second'));
      writer.update(account('latest'));
      vault.gate!.complete();
      await writer.flush();
      expect(vault.writes, ['first', 'latest']);
      expect(writer.account.sessionJson, 'latest');
      await writer.close();
    },
  );
  test('checked flush refuses an unsaved refresh and can recover', () async {
    final vault = TestVault()..locked = true;
    final writer = SessionPersistence(account('initial'), vault);
    writer.update(account('refresh'));
    await expectLater(writer.flushChecked(), throwsA(isA<ChatFailure>()));
    expect(writer.account.sessionJson, 'initial');
    vault.locked = false;
    await writer.flushChecked();
    expect(writer.account.sessionJson, 'refresh');
    await writer.close();
  });
  test(
    'revocation waits for an in-flight write and discards newer retries',
    () async {
      final vault = TestVault()..gate = Completer<void>();
      final writer = SessionPersistence(account('initial'), vault);
      writer.update(account('first'));
      writer.update(account('newer'));
      var stopped = false;
      final discard = writer.discard().then((_) => stopped = true);
      await Future<void>.delayed(Duration.zero);
      expect(stopped, isFalse);
      writer.update(account('after revocation'));
      vault.gate!.complete();
      await discard;
      expect(vault.writes, ['first']);
    },
  );
  testWidgets('Keychain failure stays visible and retries the latest token', (
    tester,
  ) async {
    final vault = TestVault()..locked = true;
    final writer = SessionPersistence(account('initial'), vault);
    writer.update(account('refresh'));
    await tester.pump();
    expect(writer.warning.value, contains('Keychain'));
    expect(writer.account.sessionJson, 'initial');
    vault.locked = false;
    await tester.pump(const Duration(seconds: 11));
    expect(writer.warning.value, isNull);
    expect(vault.writes, ['refresh']);
    await writer.close();
    writer.update(account('after logout'));
    expect(vault.writes, ['refresh']);
  });
}
