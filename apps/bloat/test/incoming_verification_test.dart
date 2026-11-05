import 'dart:async';

import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/features/account/account_panel.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart';
import 'verification_dialog_test.dart' show TestVerification;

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
