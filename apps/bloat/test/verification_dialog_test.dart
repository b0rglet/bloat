import 'package:bloat/app/glass_widgets.dart';

import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/features/account/account_panel.dart';

class TestVerification implements VerificationSession {
  final updates = StreamController<VerificationState>.broadcast(sync: true);
  var confirmations = 0;
  final cancellations = <bool>[];
  @override
  Stream<VerificationState> watch() => updates.stream;
  @override
  Future<void> confirm() async {
    confirmations++;
  }

  @override
  Future<void> cancel({bool mismatch = false}) async {
    cancellations.add(mismatch);
  }
}

const code = VerificationState(
  stage: 'compare',
  deviceId: 'TRUSTED',
  emoji: ['🐶', '🌳', '🎸', '🚀', '🍎', '🎂', '📚'],
  labels: ['Dog', 'Tree', 'Guitar', 'Rocket', 'Apple', 'Cake', 'Books'],
  decimals: [1234, 5678, 9012],
);
void main() {
  testWidgets(
    'verification requires an explicit code comparison and both confirmations',
    (tester) async {
      final session = TestVerification();
      await tester.pumpWidget(
        BloatApplication(home: VerificationDialog(session: session)),
      );
      expect(find.text('They match'), findsNothing);
      expect(session.confirmations, 0);
      session.updates.add(code);
      await tester.pump();
      expect(find.text('1234   5678   9012'), findsOneWidget);
      expect(find.text('Dog'), findsOneWidget);
      expect(session.confirmations, 0);
      await tester.tap(find.text('They match'));
      await tester.pump();
      expect(session.confirmations, 1);
      expect(find.text('They match'), findsNothing);
      expect(find.text('Device verified'), findsNothing);
      session.updates.add(const VerificationState(stage: 'done'));
      await tester.pump();
      expect(find.text('Device verified'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await session.updates.close();
    },
  );
  testWidgets('a mismatch cancels verification without trusting the device', (
    tester,
  ) async {
    final session = TestVerification();
    await tester.pumpWidget(
      BloatApplication(
        home: Builder(
          builder: (context) => BloatTextButton(
            onPressed: () => showBloatDialog<void>(
              context: context,
              builder: (_) => VerificationDialog(session: session),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pump(const Duration(milliseconds: 300));
    session.updates.add(code);
    await tester.pump();
    await tester.tap(find.text('They don’t match'));
    await tester.pumpAndSettle();
    expect(session.confirmations, 0);
    expect(session.cancellations, contains(true));
    expect(find.text('Verify this device'), findsNothing);
    await session.updates.close();
  });
}
