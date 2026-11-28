import 'dart:async';

import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_coordinator.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/features/rooms/room_sidebar.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'notification_coordinator_test.dart' show TestDesktop;
import 'read_coordinator_test.dart' show ReadTestBackend;
import 'read_state_test.dart' show ids, message;
import 'support/generic_platform.dart';

class _Backend extends ReadTestBackend {
  @override
  bool get isPreview => false;
}

void main() {
  useGenericPlatform();
  late _Backend backend;
  late ChatController controller;
  late TestDesktop desktop;
  late ReadCoordinator reads;

  Future<void> showShell(
    WidgetTester tester, {
    required Future<void> Function() onLogout,
    bool withNavigator = true,
  }) async {
    tester.view.physicalSize = const Size(1180, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    backend = _Backend();
    controller = ChatController(backend)..start();
    desktop = TestDesktop()
      ..current = const DesktopStatus(permission: 'denied', focused: true);
    reads = ReadCoordinator(controller, desktop: desktop);
    addTearDown(() async {
      await reads.dispose();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(controller.dispose);
      await backend.roomStream.close();
      await desktop.eventStream.close();
    });
    backend.roomStream.add(
      RoomListUpdate(rooms: [backend.current], status: ConnectionStatus.online),
    );
    // The intentionally invalid host exercises route setup without mounting
    // a selected timeline, whose text selection independently needs an Overlay.
    if (withNavigator) {
      await controller.selectRoom(backend.current);
      backend.timelines[controller.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: controller.timelineGeneration,
          sequence: 0,
          messages: ids.map(message).toList(),
          readEventId: ids.first,
          fullyReadEventId: ids.first,
          readStartKnown: true,
        ),
      );
    }
    await tester.pump();
    final shell = DesktopShell(
      controller: controller,
      onLogout: onLogout,
      onToggleTheme: () {},
    );
    await tester.pumpWidget(
      BloatApplication(
        home: shell,
        builder: withNavigator ? null : (_, _) => shell,
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  }

  Future<void> openConfirmation(WidgetTester tester) async {
    await tester.tap(
      find.byWidgetPredicate(
        (widget) => widget is BloatIconButton && widget.tooltip == 'Sign out',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Sign out of Bloat?'), findsOneWidget);
  }

  void reportVisible() {
    controller.visibility.value = ConversationVisibility(
      roomId: backend.current.id,
      generation: controller.timelineGeneration,
      messages: const [MessageVisibility(r'$y', 0, 1, 42)],
    );
  }

  genericTestWidgets('sign-out confirmation interrupts reads until Cancel', (
    tester,
  ) async {
    var logouts = 0;
    await showShell(tester, onLogout: () async => logouts++);
    await reads.start();
    reportVisible();
    await tester.pump(const Duration(milliseconds: 100));
    expect(controller.reads.locallyViewed(backend.current.id, r'$y'), isFalse);

    await openConfirmation(tester);
    // Viewport reports can still arrive from the conversation behind a modal.
    reportVisible();
    await tester.pump(const Duration(seconds: 1));
    expect(controller.reads.locallyViewed(backend.current.id, r'$y'), isFalse);
    expect(backend.calls, isEmpty);
    expect(controller.conversationObscured.value, isTrue);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(controller.conversationObscured.value, isFalse);
    reportVisible();
    await tester.pump(const Duration(milliseconds: 500));
    expect(controller.reads.locallyViewed(backend.current.id, r'$y'), isTrue);
    expect(backend.calls, isNotEmpty);
    expect(logouts, 0);
    reads.pause();
  });

  for (final fails in [false, true]) {
    genericTestWidgets(
      'confirmation releases its hold before logout ${fails ? 'failure' : 'success'}',
      (tester) async {
        var logouts = 0;
        bool? obscuredAtLogout;
        final result = Completer<void>();
        await showShell(
          tester,
          onLogout: () {
            logouts++;
            obscuredAtLogout = controller.conversationObscured.value;
            return result.future;
          },
        );
        await openConfirmation(tester);
        expect(controller.conversationObscured.value, isTrue);
        await tester.tap(find.text('Sign out'));
        await tester.pumpAndSettle();
        expect(logouts, 1);
        expect(obscuredAtLogout, isFalse);
        expect(controller.conversationObscured.value, isFalse);
        if (fails) {
          result.completeError(const ChatFailure('Fixture sign-out failed'));
        } else {
          result.complete();
        }
        await tester.pumpAndSettle();
        expect(controller.conversationObscured.value, isFalse);
        expect(
          find.text('Fixture sign-out failed'),
          fails ? findsOneWidget : findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  genericTestWidgets('failed dialog setup releases only the sign-out hold', (
    tester,
  ) async {
    var logouts = 0;
    await showShell(
      tester,
      onLogout: () async => logouts++,
      withNavigator: false,
    );
    final releaseOtherOverlay = controller.obscureConversation();
    final errors = <Object>[];
    final sidebar = tester.widget<RoomSidebar>(find.byType(RoomSidebar));
    runZonedGuarded(sidebar.onSignOut, (error, _) => errors.add(error));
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
    expect(logouts, 0);
  });
}
