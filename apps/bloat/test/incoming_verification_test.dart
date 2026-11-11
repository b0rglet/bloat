import 'dart:async';

import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/features/account/account_panel.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart';
import 'verification_dialog_test.dart' show TestVerification, code;

class IncomingFixture extends ControlledBackend
    implements IncomingVerificationBackend {
  final incoming = StreamController<List<DeviceVerificationOffer>>.broadcast(
    sync: true,
  );
  final accepted = <String>[], rejected = <String>[];
  final verification = TestVerification();
  @override
  Stream<List<DeviceVerificationOffer>> watchVerificationOffers() =>
      incoming.stream;
  @override
  Future<VerificationSession> acceptVerificationOffer(String id) async {
    accepted.add(id);
    return verification;
  }

  @override
  Future<void> rejectVerificationOffer(String id) async {
    rejected.add(id);
    incoming.add([]);
  }
}

void main() {
  testWidgets(
    'incoming other-user request names both accounts and never auto-confirms',
    (tester) async {
      final backend = IncomingFixture();
      final controller = ChatController(backend)..start();
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: AccountPanel(backend: backend, controller: controller),
          ),
        ),
      );
      backend.incoming.add(const [
        DeviceVerificationOffer(
          id: 'opaque-other-user-flow',
          userId: '@other:remote.test',
          deviceId: 'REMOTE-DEVICE',
        ),
      ]);
      await tester.pumpAndSettle();
      expect(
        find.textContaining(
          'From: @other:remote.test\nYour account: @tester:test\nDevice: REMOTE-DEVICE',
        ),
        findsOneWidget,
      );
      expect(find.text('Verify another device'), findsNothing);
      expect(
        find.textContaining('started verification on your other device'),
        findsNothing,
      );
      expect(backend.accepted, isEmpty);
      await tester.tap(find.text('Accept'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(backend.accepted, ['opaque-other-user-flow']);
      expect(find.text('Your account: @tester:test'), findsOneWidget);
      expect(find.text('Verify: @other:remote.test'), findsOneWidget);
      expect(find.text('Verify this device'), findsNothing);
      expect(backend.verification.confirmations, 0);
      backend.verification.updates.add(code);
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('trusted channel'), findsWidgets);
      expect(backend.verification.confirmations, 0);
      backend.verification.updates.add(
        const VerificationState(stage: 'cancelled'),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('They match'), findsNothing);
      expect(find.text('Verification completed'), findsNothing);
      expect(find.textContaining('cancelled or expired'), findsOneWidget);
      expect(backend.verification.confirmations, 0);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() async {
        await controller.dispose();
        await backend.incoming.close();
        await backend.verification.updates.close();
      });
    },
  );
  for (final accept in [false, true]) {
    testWidgets(
      'incoming request requires explicit ${accept ? 'acceptance' : 'rejection'} and shows full device identity',
      (tester) async {
        final backend = IncomingFixture();
        final controller = ChatController(backend)..start();
        await tester.pumpWidget(
          BloatApplication(
            theme: bloatTheme(Brightness.dark),
            home: CupertinoPageScaffold(
              child: AccountPanel(backend: backend, controller: controller),
            ),
          ),
        );
        backend.incoming.add(const [
          DeviceVerificationOffer(
            id: 'opaque-flow',
            userId: '@tester:test',
            deviceId: 'FULL-OTHER-DEVICE-ID',
          ),
        ]);
        await tester.pumpAndSettle();
        expect(find.textContaining('FULL-OTHER-DEVICE-ID'), findsOneWidget);
        expect(backend.accepted, isEmpty);
        expect(backend.rejected, isEmpty);
        await tester.tap(find.text(accept ? 'Accept' : 'Reject'));
        await tester.pump(const Duration(milliseconds: 300));
        expect(backend.accepted, accept ? ['opaque-flow'] : isEmpty);
        expect(backend.rejected, accept ? isEmpty : ['opaque-flow']);
        expect(backend.verification.confirmations, 0);
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(() async {
          await controller.dispose();
          await backend.incoming.close();
          await backend.verification.updates.close();
        });
      },
    );
  }
}
