import 'dart:async';

import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/features/account/account_panel.dart';
import 'package:bloat/features/rooms/room_sidebar.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show ControlledBackend;

Future<ChatController> _showShell(
  WidgetTester tester, {
  bool withNavigator = true,
  GlobalKey<NavigatorState>? navigatorKey,
}) async {
  tester.view.physicalSize = const Size(1180, 780);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final controller = ChatController(ControlledBackend())..start();
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(controller.dispose);
  });
  final shell = DesktopShell(
    controller: controller,
    onLogout: () async {},
    onToggleTheme: () {},
  );
  await tester.pumpWidget(
    BloatApplication(
      navigatorKey: navigatorKey,
      home: shell,
      // An intentionally invalid host makes route setup fail before a dialog
      // opens, without mocking the production callback or corrupting a route.
      builder: withNavigator ? null : (_, _) => shell,
    ),
  );
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
  return controller;
}

void main() {
  for (final account in [false, true]) {
    final name = account ? 'account settings' : 'room switcher';

    VoidCallback open(WidgetTester tester) {
      final sidebar = tester.widget<RoomSidebar>(find.byType(RoomSidebar));
      return account ? sidebar.onAccountSettings! : sidebar.onSwitchRoom;
    }

    testWidgets('$name releases only its own hold when route setup fails', (
      tester,
    ) async {
      final controller = await _showShell(tester, withNavigator: false);
      final releaseOtherOverlay = controller.obscureConversation();
      final errors = <Object>[];
      runZonedGuarded(open(tester), (error, _) => errors.add(error));
      await tester.pump();
      expect(errors, hasLength(1));
      expect(
        errors.single,
        isA<FlutterError>().having(
          (error) => error.toString(),
          'route setup error',
          contains('does not include a Navigator'),
        ),
      );
      expect(controller.conversationObscured.value, isTrue);
      releaseOtherOverlay();
      expect(controller.conversationObscured.value, isFalse);
    });

    testWidgets('$name stays obscured until normal dismissal', (tester) async {
      final navigatorKey = GlobalKey<NavigatorState>();
      final controller = await _showShell(tester, navigatorKey: navigatorKey);
      open(tester)();
      await tester.pumpAndSettle();
      expect(controller.conversationObscured.value, isTrue);
      if (account) {
        expect(find.byType(AccountPanel), findsOneWidget);
      } else {
        expect(find.text('Go to a conversation…'), findsOneWidget);
      }
      navigatorKey.currentState!.pop();
      await tester.pumpAndSettle();
      expect(controller.conversationObscured.value, isFalse);
      expect(tester.takeException(), isNull);
    });
  }
}
