import 'dart:async';

import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'support/room_notification_backend.dart';

void main() {
  late RoomNotificationTestBackend backend;
  late ChatController controller;
  Future<void> showApp(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1180, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    backend = RoomNotificationTestBackend();
    controller = ChatController(backend)..start();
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
    await tester.pumpAndSettle();
  }

  Future<void> menu(WidgetTester tester, String room) async {
    await tester.tap(
      find.byKey(ValueKey('room-$room')),
      buttons: kSecondaryMouseButton,
    );
    await tester.pump();
  }

  Future<void> closeApp(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(controller.dispose);
  }

  testWidgets(
    'ellipsis and keyboard open the same room menu without selecting it',
    (tester) async {
      await showApp(tester);
      await tester.tap(find.byKey(ValueKey('room-${secondRoom.id}')));
      await tester.pumpAndSettle();
      final options = find.bySemanticsLabel('Options for ${firstRoom.name}');
      await tester.tap(options);
      await tester.pumpAndSettle();
      expect(find.text('Copy room link'), findsOneWidget);
      await tester.tap(find.text('Leave room…'));
      await tester.pumpAndSettle();
      expect(find.text('Leave ${firstRoom.name}?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(backend.actions, isEmpty);
      expect(controller.selection.value?.id, secondRoom.id);
      final buttonContext = tester.element(options);
      final node = Focus.of(buttonContext);
      node.requestFocus();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.f10);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(find.text('Room details…'), findsOneWidget);
      await tester.tap(find.text('Leave room…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Leave room'));
      await tester.pumpAndSettle();
      expect(backend.actions, ['leave:${firstRoom.id}']);
      expect(controller.selection.value?.id, secondRoom.id);
      await closeApp(tester);
    },
  );

  testWidgets(
    'right-click mute preserves selection and typing, exposes busy and confirmed muted state',
    (tester) async {
      await showApp(tester);
      await tester.tap(find.byKey(ValueKey('room-${secondRoom.id}')));
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('message-input'));
      await tester.enterText(input, 'Keep composing');
      backend.actionGate = Completer<void>();
      await menu(tester, firstRoom.id);
      expect(controller.selection.value!.id, secondRoom.id);
      await tester.tap(find.text('Mute conversation'));
      await tester.pump();
      expect(find.byKey(ValueKey('room-busy-${firstRoom.id}')), findsOneWidget);
      expect(find.byKey(ValueKey('room-muted-${firstRoom.id}')), findsNothing);
      await tester.tap(find.byKey(ValueKey('room-${firstRoom.id}')));
      await tester.pump();
      expect(tester.widget<BloatTextField>(input).enabled, isTrue);
      await tester.enterText(input, 'Typing while mute saves');
      await menu(tester, firstRoom.id);
      expect(find.text('Muting…'), findsOneWidget);
      await tester.tap(find.text('Muting…'));
      await tester.pump();
      expect(backend.actions, ['mute:${firstRoom.id}:true']);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      backend.actionGate!.complete();
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('room-busy-${firstRoom.id}')), findsNothing);
      expect(
        find.byKey(ValueKey('room-muted-${firstRoom.id}')),
        findsOneWidget,
      );
      expect(controller.draftFor(firstRoom.id), 'Typing while mute saves');
      expect(controller.draftFor(secondRoom.id), 'Keep composing');
      await menu(tester, firstRoom.id);
      await tester.tap(find.text('Unmute conversation'));
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('room-muted-${firstRoom.id}')), findsNothing);
      expect(
        controller.selection.value!.notificationMode,
        RoomNotificationMode.mentionsAndKeywords,
      );
      expect(tester.takeException(), isNull);
      await closeApp(tester);
    },
  );

  testWidgets(
    'mute failure is visible and retryable without an unhandled future',
    (tester) async {
      await showApp(tester);
      backend.failure = 'Fixture could not save notification settings';
      await menu(tester, firstRoom.id);
      await tester.tap(find.text('Mute conversation'));
      await tester.pumpAndSettle();
      expect(find.text(backend.failure!), findsOneWidget);
      expect(find.byKey(ValueKey('room-muted-${firstRoom.id}')), findsNothing);
      expect(find.byKey(ValueKey('room-busy-${firstRoom.id}')), findsNothing);
      backend.failure = null;
      await menu(tester, firstRoom.id);
      await tester.tap(find.text('Mute conversation'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(ValueKey('room-muted-${firstRoom.id}')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await closeApp(tester);
    },
  );

  testWidgets('unknown SDK settings cannot be toggled', (tester) async {
    await showApp(tester);
    backend.publish(rooms: [firstRoom, secondRoom]);
    await tester.pump();
    await menu(tester, firstRoom.id);
    expect(find.text('Notification settings unavailable'), findsOneWidget);
    await tester.tap(find.text('Notification settings unavailable'));
    await tester.pump();
    expect(backend.actions, isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await closeApp(tester);
  });
}
