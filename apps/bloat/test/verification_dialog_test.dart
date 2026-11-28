import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';

import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/about/licenses_panel.dart';
import 'package:bloat/features/account/account_panel.dart';

import 'support/multi_account_backend.dart';
import 'support/generic_platform.dart';

class TestVerification implements VerificationSession {
  final updates = StreamController<VerificationState>.broadcast(sync: true);
  var confirmations = 0;
  final cancellations = <bool>[];
  Completer<void>? cancellationGate;
  Completer<void>? confirmationGate;
  Object? cancellationError, confirmationError;
  bool synchronousCancelFailure = false;
  @override
  Stream<VerificationState> watch() => updates.stream;
  @override
  Future<void> confirm() async {
    confirmations++;
    await confirmationGate?.future;
    if (confirmationError != null) throw confirmationError!;
  }

  @override
  Future<void> cancel({bool mismatch = false}) {
    cancellations.add(mismatch);
    if (synchronousCancelFailure) {
      throw StateError('Private cancellation error');
    }
    return _cancel();
  }

  Future<void> _cancel() async {
    await cancellationGate?.future;
    if (cancellationError != null) throw cancellationError!;
  }
}

const code = VerificationState(
  stage: 'compare',
  deviceId: 'TRUSTED',
  emoji: ['🐶', '🌳', '🎸', '🚀', '🍎', '🎂', '📚'],
  labels: ['Dog', 'Tree', 'Guitar', 'Rocket', 'Apple', 'Cake', 'Books'],
  decimals: [1234, 5678, 9012],
);

Future<void> openVerification(
  WidgetTester tester,
  TestVerification session,
) async {
  addTearDown(() async {
    final cancel = session.cancellationGate;
    if (cancel != null && !cancel.isCompleted) cancel.complete();
    final confirm = session.confirmationGate;
    if (confirm != null && !confirm.isCompleted) confirm.complete();
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    await session.updates.close();
  });
  await tester.pumpWidget(
    BloatApplication(
      home: Builder(
        builder: (context) => BloatTextButton(
          onPressed: () => showBloatDialog<void>(
            context: context,
            barrierDismissible: false,
            builder: (_) => VerificationDialog(session: session),
          ),
          child: const Text('Open verification'),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open verification'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'terminal verification trust error stays actionable and removes confirmation',
    (tester) async {
      final session = TestVerification();
      await openVerification(tester, session);
      session.updates.add(code);
      await tester.pumpAndSettle();
      session.updates.addError(
        const ChatFailure(
          'The code matched but the user identity was not verified. Restore your signing keys and try again.',
        ),
      );
      await tester.pump();
      expect(
        find.textContaining('user identity was not verified'),
        findsOneWidget,
      );
      expect(
        find.text('Verification disconnected. Cancel and try again.'),
        findsNothing,
      );
      expect(find.text('They match'), findsNothing);
      expect(find.text('They don’t match'), findsNothing);
      session.updates.add(const VerificationState(stage: 'done'));
      await tester.pump();
      expect(find.text('Device verified'), findsNothing);
      expect(session.confirmations, 0);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(session.cancellations, [false]);
    },
  );
  genericTestWidgets(
    'Cancel dismisses locally while cancellation remains pending',
    (tester) async {
      final gate = Completer<void>();
      final session = TestVerification()..cancellationGate = gate;
      await openVerification(tester, session);
      session.updates.addError(StateError('Private stream failure'));
      await tester.pump();
      expect(
        find.text('Verification disconnected. Cancel and try again.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(gate.isCompleted, isFalse);
      expect(
        find.byType(VerificationDialog, skipOffstage: false),
        findsNothing,
      );
      expect(find.text('Open verification').hitTestable(), findsOneWidget);
      expect(session.cancellations, [false]);
      expect(session.confirmations, 0);
      gate.completeError(StateError('Private late cancellation error'));
      await tester.pump();
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'Cancel dismisses locally when a disconnected session rejects it',
    (tester) async {
      final session = TestVerification()
        ..cancellationError = StateError('Private cancellation error');
      await openVerification(tester, session);
      session.updates.addError(StateError('Private stream failure'));
      await tester.pump();
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        find.byType(VerificationDialog, skipOffstage: false),
        findsNothing,
      );
      expect(find.text('Open verification').hitTestable(), findsOneWidget);
      expect(session.cancellations, [false]);
      expect(session.confirmations, 0);
      expect(tester.takeException(), isNull);
    },
  );

  for (final (mismatch, aboutFirst) in [
    (false, false),
    (true, false),
    (false, true),
    (true, true),
  ]) {
    genericTestWidgets(
      '${mismatch ? 'mismatch' : 'cancel'} with About ${aboutFirst ? 'already open' : 'opened later'} removes only verification before delivery',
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
        final action = find.text(mismatch ? 'They don’t match' : 'Cancel');
        final cancel = tester
            .widget<BloatTextButton>(
              find.ancestor(of: action, matching: find.byType(BloatTextButton)),
            )
            .onPressed!;
        if (!aboutFirst) {
          await tester.tap(action);
          await tester.pump();
        }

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
        if (aboutFirst) cancel();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(gate.isCompleted, isFalse);
        expect(find.byType(LicensesPanel), findsOneWidget);
        expect(
          find.byType(VerificationDialog, skipOffstage: false),
          findsNothing,
        );
        expect(session.cancellations, [mismatch]);
        expect(session.confirmations, 0);
        gate.completeError(StateError('Private late cancellation error'));
        await tester.pump();
        expect(find.byType(LicensesPanel), findsOneWidget);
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

  for (final mismatch in [false, true]) {
    genericTestWidgets(
      '${mismatch ? 'Mismatch' : 'Cancel'} closes even if cancellation throws synchronously',
      (tester) async {
        final session = TestVerification()..synchronousCancelFailure = true;
        await openVerification(tester, session);
        session.updates.add(code);
        await tester.pump();
        await tester.tap(find.text(mismatch ? 'They don’t match' : 'Cancel'));
        await tester.pumpAndSettle();
        expect(
          find.byType(VerificationDialog, skipOffstage: false),
          findsNothing,
        );
        expect(session.cancellations, [mismatch]);
        expect(session.confirmations, 0);
        expect(tester.takeException(), isNull);
      },
    );
  }

  genericTestWidgets(
    'stale cancellation and confirmation callbacks cannot restart a dismissed flow',
    (tester) async {
      final gate = Completer<void>();
      final session = TestVerification()..cancellationGate = gate;
      await openVerification(tester, session);
      session.updates.add(code);
      await tester.pump();
      final cancel = tester
          .widget<BloatTextButton>(
            find.ancestor(
              of: find.text('They don’t match'),
              matching: find.byType(BloatTextButton),
            ),
          )
          .onPressed!;
      final confirm = tester
          .widget<BloatButton>(
            find.ancestor(
              of: find.text('They match'),
              matching: find.byType(BloatButton),
            ),
          )
          .onPressed!;
      cancel();
      cancel();
      confirm();
      await tester.pumpAndSettle();
      expect(
        find.byType(VerificationDialog, skipOffstage: false),
        findsNothing,
      );
      cancel();
      confirm();
      gate.complete();
      await tester.pump();
      expect(session.cancellations, [true]);
      expect(session.confirmations, 0);
      expect(tester.takeException(), isNull);
    },
  );

  for (final completed in [false, true]) {
    genericTestWidgets(
      'disposal ${completed ? 'preserves completed verification' : 'still cancels an abandoned flow'}',
      (tester) async {
        final session = TestVerification()..synchronousCancelFailure = true;
        await openVerification(tester, session);
        if (completed) {
          session.updates.add(const VerificationState(stage: 'done'));
          await tester.pump();
        }
        expect(session.updates.hasListener, isTrue);
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        expect(session.updates.hasListener, isFalse);
        expect(session.cancellations, completed ? isEmpty : [false]);
        expect(session.confirmations, 0);
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final safeError in [false, true]) {
    genericTestWidgets(
      'confirmation ${safeError ? 'mapped' : 'unexpected'} failure stays visible and can be retried',
      (tester) async {
        final gate = Completer<void>();
        final session = TestVerification()..confirmationGate = gate;
        await openVerification(tester, session);
        session.updates.add(code);
        await tester.pump();
        await tester.tap(find.text('They match'));
        await tester.pump();
        final cancel = tester.widget<BloatTextButton>(
          find.ancestor(
            of: find.text('Cancel'),
            matching: find.byType(BloatTextButton),
          ),
        );
        expect(cancel.onPressed, isNull);
        expect(find.byType(VerificationDialog), findsOneWidget);
        expect(find.text('Device verified'), findsNothing);
        gate.completeError(
          safeError
              ? const ChatFailure('Could not send your confirmation.')
              : StateError('Private confirmation error'),
        );
        await tester.pump();
        expect(
          find.text(
            safeError
                ? 'Could not send your confirmation.'
                : 'Could not complete verification. Try again.',
          ),
          findsOneWidget,
        );
        expect(find.textContaining('Private confirmation'), findsNothing);
        expect(find.byType(VerificationDialog), findsOneWidget);
        expect(find.text('Device verified'), findsNothing);
        expect(session.cancellations, isEmpty);
        session.confirmationGate = null;
        await tester.tap(find.text('They match'));
        await tester.pump();
        expect(session.confirmations, 2);
        expect(
          find.text('Waiting for confirmation on your other device…'),
          findsOneWidget,
        );
        expect(find.text('Device verified'), findsNothing);
        session.updates.add(const VerificationState(stage: 'done'));
        await tester.pump();
        expect(find.text('Device verified'), findsOneWidget);
        await tester.tap(find.text('Done'));
        await tester.pumpAndSettle();
        expect(
          find.byType(VerificationDialog, skipOffstage: false),
          findsNothing,
        );
        expect(session.cancellations, isEmpty);
        expect(tester.takeException(), isNull);
      },
    );
  }
  genericTestWidgets(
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
  genericTestWidgets(
    'a mismatch cancels verification without trusting the device',
    (tester) async {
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
      expect(session.cancellations, [true]);
      expect(find.text('Verify this device'), findsNothing);
      await session.updates.close();
    },
  );
}
