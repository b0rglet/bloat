import 'dart:ui' show SemanticsAction;

import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/workspace.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart';
import 'navigation_chrome_test.dart' show GroupedBackend;
import 'thread_panes_test.dart' show settleController;
import 'support/generic_platform.dart';

class RestoredSidebarBackend extends GroupedBackend {
  RestoredSidebarBackend(this._initialWorkspace);
  final WorkspaceSnapshot _initialWorkspace;
  @override
  WorkspaceSnapshot get initialWorkspace => _initialWorkspace;
  @override
  Stream<RoomListUpdate> watchRooms() => super.watchRooms().map(
    (update) => RoomListUpdate(
      status: update.status,
      rooms: [
        ...update.rooms,
        for (var i = 0; i < 40; i++)
          ChatRoom(id: '!scroll$i:test', name: 'Scroll room $i'),
      ],
    ),
  );
}

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'keyboard, accessibility and double click resize both side panels',
    (tester) async {
      tester.view.physicalSize = const Size(1450, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final backend = RestoredSidebarBackend(const WorkspaceSnapshot());
      final main = ChatController(backend)..start();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await settleController(tester, main.dispose());
      });
      await main.selectRoom(firstRoom);
      backend.publish(main, 'Main message');
      main.showThreads();
      await tester.pumpWidget(
        BloatApplication(
          home: DesktopShell(
            controller: main,
            onLogout: () async {},
            onToggleTheme: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (final (divider, pane, name, step) in [
        ('sidebar-resize', 'sidebar-glass', 'Conversation list width', 8.0),
        ('thread-panel-resize', 'thread-panel', 'Inspector width', -8.0),
      ]) {
        final handle = find.byKey(ValueKey(divider));
        final panel = find.byKey(ValueKey(pane));
        final initial = tester.getSize(panel).width;
        final before = tester.getCenter(handle).dx;
        final control = find.bySemanticsLabel(name);
        final target = find.descendant(
          of: handle,
          matching: find.byType(GestureDetector),
        );
        Focus.of(tester.element(target)).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(tester.getSize(panel).width, initial + step);
        expect(tester.getCenter(handle).dx, before + 8);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pumpAndSettle();
        expect(tester.getSize(panel).width, initial);
        final node = tester.getSemantics(control);
        expect(node.value, '${initial.round()} pixels');
        node.owner!.performAction(node.id, SemanticsAction.increase);
        await tester.pumpAndSettle();
        expect(tester.getSize(panel).width, initial + 8);
        await tester.sendKeyEvent(LogicalKeyboardKey.home);
        await tester.pumpAndSettle();
        expect(tester.getSize(panel).width, initial);
        node.owner!.performAction(node.id, SemanticsAction.decrease);
        await tester.pumpAndSettle();
        expect(tester.getSize(panel).width, initial - 8);
        await tester.tap(handle);
        await tester.pump(const Duration(milliseconds: 80));
        await tester.tap(handle);
        await tester.pumpAndSettle();
        expect(tester.getSize(panel).width, initial);
      }
      await main.flushLocalState();
      expect(backend.saved!.sidebarWidth, 280);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );
  genericTestWidgets(
    'left divider accepts real mouse drags, clamps width and restores it',
    (tester) async {
      tester.view.physicalSize = const Size(1320, 820);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var backend = RestoredSidebarBackend(const WorkspaceSnapshot());
      var main = ChatController(backend)..start();
      Future<void> show() async {
        await main.selectRoom(firstRoom);
        backend.publish(main, 'Main message');
        await tester.pumpWidget(
          BloatApplication(
            home: DesktopShell(
              controller: main,
              onLogout: () async {},
              onToggleTheme: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await show();
      final sidebar = find.byKey(const ValueKey('sidebar-glass'));
      final handle = find.byKey(const ValueKey('sidebar-resize'));
      expect(tester.getSize(handle).height, 820);
      Future<void> drag(double dx, double y) async {
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        final start = Offset(tester.getCenter(handle).dx, y);
        await mouse.addPointer(location: start);
        await mouse.down(start);
        await mouse.moveBy(Offset(dx, 0));
        await mouse.up();
        await mouse.removePointer();
        await tester.pumpAndSettle();
      }

      final initial = tester.getSize(sidebar).width;
      final trackpad = await tester.createGesture(
        kind: PointerDeviceKind.trackpad,
      );
      var point = tester.getCenter(handle);
      await trackpad.panZoomStart(point);
      await trackpad.panZoomUpdate(
        point,
        pan: const Offset(100, 0),
        timeStamp: const Duration(milliseconds: 32),
      );
      await trackpad.panZoomEnd(timeStamp: const Duration(milliseconds: 64));
      await tester.pumpAndSettle();
      expect(
        tester.getSize(sidebar).width,
        initial,
        reason: 'Two-finger panning is not a resize drag.',
      );
      final position = tester
          .state<ScrollableState>(
            find
                .descendant(
                  of: sidebar,
                  matching: find.byWidgetPredicate(
                    (widget) =>
                        widget is Scrollable &&
                        widget.axisDirection == AxisDirection.down,
                  ),
                )
                .first,
          )
          .position;
      point = Offset(tester.getRect(sidebar).right - 1, 400);
      await trackpad.panZoomStart(point);
      for (var step = 1; step <= 3; step++) {
        await trackpad.panZoomUpdate(
          point,
          pan: Offset(0, -60.0 * step),
          timeStamp: Duration(milliseconds: 100 + step * 32),
        );
        await tester.pump();
      }
      expect(
        position.pixels,
        greaterThan(0),
        reason:
            'Trackpad scrolling reaches the list under the transparent handle.',
      );
      await trackpad.panZoomEnd(timeStamp: const Duration(milliseconds: 220));
      await tester.pumpAndSettle();
      expect(tester.getSize(sidebar).width, initial);
      await drag(60, 400);
      expect(tester.getSize(sidebar).width, closeTo(initial + 60, 1));
      await drag(1000, 12);
      expect(tester.getSize(sidebar).width, 380);
      await drag(-1000, 790);
      expect(tester.getSize(sidebar).width, 220);
      await main.flushLocalState();
      expect(backend.saved!.sidebarWidth, 220);
      final saved = backend.saved!;
      await tester.pumpWidget(const SizedBox());
      await settleController(tester, main.dispose());
      backend = RestoredSidebarBackend(saved);
      main = ChatController(backend)..start();
      await show();
      expect(tester.getSize(sidebar).width, 220);
      expect(
        tester.getSize(find.byKey(const ValueKey('spaces-rail'))).width,
        58,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await settleController(tester, main.dispose());
    },
  );
}
