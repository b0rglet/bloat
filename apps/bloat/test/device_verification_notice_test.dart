import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/account/device_verification_notice.dart';
import 'package:flutter_test/flutter_test.dart';

SecurityInfo status(bool verified) => SecurityInfo(
  deviceId: 'FIXTURE',
  verified: verified,
  recovery: verified ? 'enabled' : 'unknown',
  backup: 'unknown',
  hasIdentity: true,
);

class AccountFake implements AccountBackend {
  bool verified = false;
  int reads = 0;
  final replies = <Future<SecurityInfo>>[];
  @override
  final ValueNotifier<String?> accountWarning = ValueNotifier<String?>(null);
  @override
  Future<SecurityInfo> securityStatus() {
    reads++;
    return replies.isEmpty
        ? Future.value(status(verified))
        : replies.removeAt(0);
  }

  @override
  Future<void> recoverKeys(String key) async {}
  @override
  Future<String> enableRecovery() async => throw UnimplementedError();
  @override
  Future<VerificationSession> requestVerification() async =>
      throw UnimplementedError();
}

class StreamingAccount extends AccountFake
    implements DeviceVerificationUpdates {
  final changes = StreamController<bool>.broadcast();
  @override
  Stream<bool> watchDeviceVerification() => changes.stream;
}

void main() {
  testWidgets(
    'unverified login is visible and completed verification stops polling',
    (tester) async {
      final account = AccountFake();
      final connection = ValueNotifier(ConnectionStatus.online);
      var opened = 0;
      await tester.pumpWidget(
        BloatApplication(
          home: DeviceVerificationNotice(
            account: account,
            connection: connection,
            onManage: () async {
              opened++;
              account.verified = true;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Verify device…'), findsOneWidget);
      await tester.tap(find.text('Verify device…'));
      await tester.pumpAndSettle();
      expect(opened, 1);
      expect(
        find.byKey(const ValueKey('device-verification-notice')),
        findsNothing,
      );
      final reads = account.reads;
      await tester.pump(const Duration(seconds: 40));
      expect(
        account.reads,
        reads,
        reason: 'A verified idle account needs no polling timer.',
      );
      await tester.pumpWidget(const SizedBox());
      connection.dispose();
      account.accountWarning.dispose();
    },
  );
  testWidgets(
    'verification on another device dismisses the notice immediately',
    (tester) async {
      final account = StreamingAccount();
      final connection = ValueNotifier(ConnectionStatus.online);
      await tester.pumpWidget(
        BloatApplication(
          home: DeviceVerificationNotice(
            account: account,
            connection: connection,
            onManage: () async {},
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Verify device…'), findsOneWidget);
      account.verified = true;
      account.changes.add(true);
      await tester.pump();
      await tester.pump();
      expect(find.text('Verify device…'), findsNothing);
      expect(account.reads, 2);
      await tester.pumpWidget(const SizedBox());
      expect(account.changes.hasListener, isFalse);
      await account.changes.close();
      account.accountWarning.dispose();
      connection.dispose();
    },
  );

  testWidgets('an unverified online device backs off between checks', (
    tester,
  ) async {
    final account = AccountFake();
    final connection = ValueNotifier(ConnectionStatus.online);
    await tester.pumpWidget(
      BloatApplication(
        home: DeviceVerificationNotice(
          account: account,
          connection: connection,
          onManage: () async {},
        ),
      ),
    );
    await tester.pump();
    expect(account.reads, 1);
    await tester.pump(const Duration(seconds: 10));
    expect(account.reads, 2);
    await tester.pump(const Duration(seconds: 10));
    expect(account.reads, 2);
    await tester.pump(const Duration(seconds: 10));
    expect(account.reads, 3);
    connection.value = ConnectionStatus.reconnecting;
    await tester.pump(const Duration(minutes: 5));
    expect(account.reads, 3);
    connection.value = ConnectionStatus.online;
    await tester.pump();
    expect(account.reads, 4);
    await tester.pumpWidget(const SizedBox());
    account.accountWarning.dispose();
    connection.dispose();
  });

  testWidgets(
    'a stale unverified response cannot undo a newer verified result',
    (tester) async {
      final account = AccountFake();
      final first = Completer<SecurityInfo>();
      account.replies.addAll([first.future, Future.value(status(true))]);
      final connection = ValueNotifier(ConnectionStatus.online);
      final key = GlobalKey<DeviceVerificationNoticeState>();
      await tester.pumpWidget(
        BloatApplication(
          home: DeviceVerificationNotice(
            key: key,
            account: account,
            connection: connection,
            onManage: () async {},
          ),
        ),
      );
      await key.currentState!.refresh();
      await tester.pump();
      first.complete(status(false));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('device-verification-notice')),
        findsNothing,
      );
      await tester.pumpWidget(const SizedBox());
      connection.dispose();
      account.accountWarning.dispose();
    },
  );
}
