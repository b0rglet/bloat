import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart';
import 'concurrent_threads_test.dart';
import 'conversation_inspector_test.dart' show InspectorBackend;
import 'thread_panes_test.dart' show settleController;
import 'support/glass_finders.dart';
import 'thread_overview_test.dart' show entry;
import 'support/generic_platform.dart';

class GroupedBackend extends InspectorBackend {
  @override
  Stream<RoomListUpdate> watchRooms() => Stream.value(
    const RoomListUpdate(
      status: ConnectionStatus.online,
      rooms: [
        firstRoom,
        secondRoom,
        ChatRoom(
          id: '!work:test',
          name: 'Work',
          isSpace: true,
          spaceChildren: ['!nested:test'],
        ),
        ChatRoom(
          id: '!nested:test',
          name: 'Engineering',
          isSpace: true,
          spaceChildren: ['!work:test', '!first:test'],
        ),
      ],
    ),
  );
}

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'Spaces rail filters nested rooms and keeps the active draft',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = GroupedBackend();
      final main = ChatController(backend)..start();
      await main.selectRoom(secondRoom);
      backend.publish(main, 'Active chat');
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
      final input = find.byKey(const ValueKey('message-input'));
      await tester.enterText(input, 'Keep this draft');
      final generation = main.timelineGeneration;
      final rail = find.byKey(const ValueKey('spaces-rail'));
      expect(
        tester.getRect(rail).right,
        lessThan(
          tester.getRect(find.byKey(const ValueKey('room-!first:test'))).left,
        ),
      );
      await tester.tap(find.byKey(const ValueKey('space-!work:test')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('room-!first:test')), findsOneWidget);
      expect(find.byKey(const ValueKey('room-!second:test')), findsNothing);
      expect(main.timelineGeneration, generation);
      expect(main.selection.value?.id, secondRoom.id);
      expect(
        tester.widget<BloatTextField>(input).controller!.text,
        'Keep this draft',
      );
      await main.flushLocalState();
      expect(backend.saved?.selectedSpaceId, '!work:test');
      await tester.tap(find.byKey(const ValueKey('space-all')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('room-!second:test')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await settleController(tester, main.dispose());
    },
  );

  genericTestWidgets(
    'room overview navigation and flush divider retain the thread',
    (tester) async {
      tester.view.physicalSize = const Size(1450, 850);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = InspectorBackend()
        ..overviewPage = ThreadOverviewPage([entry(r'$root')]);
      final main = ChatController(backend)..start();
      await main.selectRoom(firstRoom);
      await main.openThread(firstRoom, r'$root');
      final pane = main.threadPanel.value;
      (main.backend as InspectorBackend).publish(main, 'Main');
      (pane!.backend as PaneBackend).publish(pane, 'Reply');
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
      final divider = tester.widget<ColoredBox>(
        find.byKey(const ValueKey('inspector-divider-line')),
      );
      expect(divider.color.a, greaterThan(.5));
      final panel = tester.getRect(find.byKey(const ValueKey('thread-panel')));
      final mainToolbar = tester.getRect(
        find.byKey(const ValueKey('conversation-toolbar')),
      );
      final inspectorToolbar = tester.getRect(
        find.byKey(const ValueKey('inspector-toolbar')),
      );
      expect(mainToolbar.right, panel.left);
      expect(inspectorToolbar.top, mainToolbar.top);
      expect(inspectorToolbar.bottom, mainToolbar.bottom);
      expect(find.byKey(const ValueKey('inspector-sections')), findsNothing);
      await tester.tap(findGlassTooltip('All threads'));
      await tester.pumpAndSettle();
      await tester.tap(findGlassTooltip('Back to room details'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('room-info-members')));
      await tester.pumpAndSettle();
      expect(main.inspectorPage.value, ConversationInspectorPage.members);
      expect(find.byKey(const ValueKey('member-search')), findsOneWidget);
      expect(pane.visibility.value.messages, isEmpty);
      await tester.tap(findGlassTooltip('Back to room details'));
      await tester.pumpAndSettle();
      expect(main.inspectorPage.value, ConversationInspectorPage.details);
      await tester.tap(find.byKey(const ValueKey('room-info-threads')));
      await tester.pumpAndSettle();
      expect(main.threadPanel.value, same(pane));
      await tester.tap(find.byKey(const ValueKey(r'thread-summary-$root')));
      await tester.pumpAndSettle();
      expect(main.threadPanel.value, same(pane));
      expect(find.text('Reply'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await settleController(tester, main.dispose());
    },
  );
}
