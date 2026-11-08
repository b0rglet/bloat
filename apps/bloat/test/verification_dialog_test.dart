import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';

import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/features/about/licenses_panel.dart';
import 'package:bloat/features/account/account_panel.dart';

import 'support/multi_account_backend.dart';

class TestVerification implements VerificationSession {
  final updates = StreamController<VerificationState>.broadcast(sync: true);
  var confirmations = 0;
  final cancellations = <bool>[];
  Completer<void>? cancellationGate;
  @override
  Stream<VerificationState> watch() => updates.stream;
  @override
  Future<void> confirm() async {
    confirmations++;
  }

  @override
  Future<void> cancel({bool mismatch = false}) async {
    cancellations.add(mismatch);
    await cancellationGate?.future;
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
  for (final mismatch in [false, true]) {
    testWidgets(
      '${mismatch ? 'mismatch' : 'cancel'} completion closes verification beneath native About',
      (tester) async {
        tester.view.physicalSize = const Size(1180, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final session = TestVerification();
        final gate = Completer<void>();
        session.cancellationGate = gate;
        addTearDown(() async {
          if (!gate.isCompleted) gate.complete();
          await tester.pumpWidget(const SizedBox());
          await tester.pumpAndSettle();
          await session.updates.close();
        });
        await tester.pumpWidget(
          BloatApp(initialBackend: MultiAccountBackend('@a:test')),
        );
        await tester.pumpAndSettle();
        unawaited(
          showBloatDialog<void>(
            context: tester.element(find.byType(DesktopShell)),
            barrierDismissible: false,
            builder: (_) => VerificationDialog(session: session),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        session.updates.add(code);
        await tester.pump();
        await tester.tap(find.text(mismatch ? 'They don’t match' : 'Cancel'));
        await tester.pump();
        expect(session.cancellations, [mismatch]);

        ByteData? reply;
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'dev.slopbot.bloat/about',
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('show'),
          ),
          (value) => reply = value,
        );
        await tester.pump();
        expect(const StandardMethodCodec().decodeEnvelope(reply!), isTrue);
        expect(find.byType(LicensesPanel), findsOneWidget);
        gate.complete();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.byType(LicensesPanel), findsOneWidget);
        expect(
          find.byType(VerificationDialog, skipOffstage: false),
          findsNothing,
        );
        final controller = tester
            .widget<DesktopShell>(
              find.byType(DesktopShell, skipOffstage: false),
            )
            .controller;
        expect(controller.conversationObscured.value, isTrue);
        Navigator.of(tester.element(find.byType(LicensesPanel))).pop();
        await tester.pumpAndSettle();
        expect(controller.conversationObscured.value, isFalse);
        expect(tester.takeException(), isNull);
      },
    );
  }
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
