import 'support/glass_finders.dart';

import 'package:bloat/app/glass_widgets.dart';

import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/features/rooms/room_dialogs.dart';

import 'support/room_backend.dart';

void main() {
  Future<void> showApp(WidgetTester tester, RoomTestBackend backend) async {
    tester.view.physicalSize = const Size(1180, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final controller = ChatController(backend)..start();
    await tester.pumpWidget(
      BloatApplication(
        theme: bloatTheme(Brightness.dark),
        home: DesktopShell(
          controller: controller,
          onLogout: () async {},
          onToggleTheme: () {},
        ),
      ),
    );
    await tester.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 5),
    );
  }

  Future<void> closeApp(WidgetTester tester) async {
    final controller = tester
        .widget<DesktopShell>(find.byType(DesktopShell))
        .controller;
    await tester.pumpWidget(const SizedBox.shrink());
    // Stream teardown can complete outside the binding's fake clock.
    await tester.runAsync(controller.dispose);
  }

  testWidgets(
    'new DM form keeps failed input and prevents duplicate submissions',
    (tester) async {
      final backend = RoomTestBackend()..failure = 'User could not be found';
      await showApp(tester, backend);
      await tester.tap(find.byKey(const ValueKey('new-conversation')));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 5),
      );
      await tester.tap(find.text('New direct message…'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 5),
      );
      final field = find.byKey(const ValueKey('room-target'));
      await tester.enterText(field, '@peer:test');
      await tester.tap(find.byKey(const ValueKey('room-submit')));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 5),
      );
      expect(find.text('User could not be found'), findsOneWidget);
      expect(
        tester.widget<BloatTextFormField>(field).controller!.text,
        '@peer:test',
      );
      backend.failure = null;
      backend.actionGate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('room-submit')));
      await tester.pump();
      expect(
        tester
            .widget<BloatButton>(find.byKey(const ValueKey('room-submit')))
            .onPressed,
        isNull,
      );
      backend.actionGate!.complete();
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 5),
      );
      expect(find.byType(RoomEntryDialog), findsNothing);
      expect(find.text('Encrypted DM'), findsWidgets);
      expect(backend.actions.length, 2);
      await closeApp(tester);
    },
  );
  testWidgets(
    'invitation exposes full inviter ID and disables both decisions while accepting',
    (tester) async {
      final backend = RoomTestBackend()..actionGate = Completer<void>();
      await showApp(tester, backend);
      await tester.tap(find.byKey(ValueKey('invitation-${incomingInvite.id}')));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 5),
      );
      expect(find.text('@peer:test'), findsOneWidget);
      expect(find.byKey(const ValueKey('message-input')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('accept-invitation')));
      await tester.pump();
      expect(
        tester
            .widget<BloatButton>(
              find.byKey(const ValueKey('accept-invitation')),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<BloatSecondaryButton>(
              find.byKey(const ValueKey('decline-invitation')),
            )
            .onPressed,
        isNull,
      );
      backend.actionGate!.complete();
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 5),
      );
      expect(find.byKey(const ValueKey('message-input')), findsOneWidget);
      await closeApp(tester);
    },
  );
  testWidgets(
    'leaving requires confirmation and returns to the empty conversation pane',
    (tester) async {
      final backend = RoomTestBackend();
      await showApp(tester, backend);
      await tester.tap(find.text('First'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 5),
      );
      await tester.enterText(
        find.byKey(const ValueKey('message-input')),
        'Unsent draft',
      );
      await tester.tap(findGlassTooltip('Room details'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 5),
      );
      await tester.tap(find.byKey(const ValueKey('leave-room')));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 5),
      );
      expect(backend.actions, isEmpty);
      await tester.tap(find.widgetWithText(BloatButton, 'Leave room'));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 5),
      );
      expect(backend.actions, ['leave:!first:test']);
      expect(find.byKey(const ValueKey('message-input')), findsNothing);
      final controller = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      expect(controller.conversationObscured.value, isFalse);
      expect(controller.draftFor('!first:test'), isEmpty);
      expect(tester.takeException(), isNull);
      await closeApp(tester);
    },
  );
}
