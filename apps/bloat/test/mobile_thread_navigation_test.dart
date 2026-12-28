import 'package:bloat/app/mobile_shell.dart';
import 'package:bloat/app/mobile_side_navigation.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/features/threads/mobile_thread_header.dart';
import 'package:bloat/features/timeline/windowed_timeline.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fold_layout/fold_layout.dart';
import 'package:glass/glass.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'conversation_inspector_test.dart' show InspectorBackend;
import 'thread_overview_test.dart' show entry;
import 'thread_panes_test.dart' show settleController;

void main() {
  testWidgets(
    'room and thread Search move between the rail and heading with the keyboard',
    (tester) async {
      const size = Size(470, 669);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.view.viewPadding = const FakeViewPadding(right: 84, bottom: 34);
      addTearDown(tester.view.reset);
      final controller = ChatController(ThreadedPreviewBackend())..start();
      final nav = AccountNavigation()
        ..updateAccounts([
          AccountView(
            id: 'preview',
            userId: controller.backend.userId,
            controller: controller,
          ),
        ]);
      final geometry = ValueNotifier(
        FoldLayout(
          viewSize: size,
          supportsReservedRegions: true,
          hingeStatus: FoldHingeStatus.closed,
          barEdge: FoldBarEdge.right,
          occlusions: const [Rect.fromLTWH(386, 0, 84, 140)],
        ),
      );
      await tester.pumpWidget(
        BloatApplication(
          home: FoldLayoutScope(
            source: geometry,
            child: MobileShell(
              controller: controller,
              navigation: nav,
              onSettings: (_, _, [_]) {},
              onAddAccount: () {},
              onLogout: () async {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('General').hitTestable());
      await tester.pumpAndSettle();
      Finder rail(String label) => find.byKey(ValueKey('mobile-tab-$label'));
      Future<void> placement(String back, String search, String last) async {
        double y(String label) => tester.getCenter(rail(label)).dy;
        expect(y(back), lessThan(y(search)));
        expect(y(search), lessThan(y(last)));
        expect(find.bySemanticsLabel(search).hitTestable(), findsOneWidget);
        tester.view.viewInsets = const FakeViewPadding(bottom: 240);
        await tester.pumpAndSettle();
        expect(rail(search), findsNothing);
        expect(find.bySemanticsLabel(search).hitTestable(), findsOneWidget);
        expect(y(back), lessThan(y(last)));
        tester.view.resetViewInsets();
        await tester.pumpAndSettle();
      }

      await placement('Back to chats', 'Search room', 'Threads');
      await tester.tap(rail('Search room'));
      await tester.pumpAndSettle();
      tester.view.viewInsets = const FakeViewPadding(bottom: 240);
      await tester.pumpAndSettle();
      final query = find.byKey(const ValueKey('cached-search-query'));
      final prompt = find.text('Type at least two characters to search.');
      final sheet = find.byKey(const ValueKey('mobile-sheet-dismiss'));
      expect(
        tester.getTopLeft(prompt).dx,
        closeTo(tester.getTopLeft(query).dx, 1),
      );
      expect(
        tester.getBottomLeft(sheet).dy,
        lessThanOrEqualTo(size.height - 240),
      );
      expect(
        tester.getBottomLeft(sheet).dy - tester.getBottomLeft(prompt).dy,
        inInclusiveRange(12, 24),
      );
      await tester.enterText(query, 'coffee');
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      final excerpt = find
          .descendant(of: sheet, matching: find.textContaining('Coffee first'))
          .first;
      expect(
        tester.getTopLeft(excerpt).dx,
        closeTo(tester.getTopLeft(query).dx, 1),
      );
      expect(
        tester
            .getTopRight(find.byKey(const ValueKey('cached-search-coverage')))
            .dx,
        closeTo(
          tester.getTopRight(find.bySemanticsLabel('Close search')).dx,
          2,
        ),
      );
      await tester.enterText(query, 'camera');
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      final onlyResult = find.widgetWithText(
        GlassButton,
        'Ten works for me. I’ll bring my camera.',
      );
      expect(
        tester.getBottomLeft(sheet).dy - tester.getBottomLeft(onlyResult).dy,
        inInclusiveRange(15, 18),
      );
      await tester.tap(find.bySemanticsLabel('Close search'));
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      await tester.tap(rail('Threads'));
      await tester.pumpAndSettle();
      expect(rail('Search thread'), findsNothing);
      await tester.tap(
        find
            .text('Saturday photo walk — where should we meet?')
            .hitTestable()
            .first,
      );
      await tester.pumpAndSettle();
      await placement('All threads', 'Search thread', 'Thread options');
      await tester.pumpWidget(const SizedBox());
      geometry.dispose();
      nav.dispose();
      await settleController(tester, controller.dispose());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'thread navigation shares one heading, follows the Duo rail and leaves the keyboard closed until tapped',
    (tester) async {
      const open = Size(951, 669);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = open;
      tester.view.viewPadding = const FakeViewPadding(right: 84, bottom: 34);
      addTearDown(tester.view.reset);
      final backend = InspectorBackend()
        ..overviewPage = ThreadOverviewPage([entry(r'$root')]);
      final controller = ChatController(backend)..start();
      final nav = AccountNavigation()
        ..updateAccounts([
          AccountView(
            id: 'one',
            userId: backend.userId,
            controller: controller,
          ),
        ]);
      final geometry = ValueNotifier(
        FoldLayout(
          viewSize: open,
          supportsReservedRegions: true,
          barEdge: FoldBarEdge.right,
          occlusions: const [Rect.fromLTWH(867, 0, 84, 124)],
        ),
      );
      await controller.selectRoom(firstRoom);
      backend.publish(controller, 'Room timeline');
      await tester.pumpWidget(
        BloatApplication(
          home: FoldLayoutScope(
            source: geometry,
            child: MobileShell(
              onSettings: (_, _, [_]) {},
              controller: controller,
              navigation: nav,
              onAddAccount: () {},
              onLogout: () async {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      Finder rail(String label) => find.byKey(ValueKey('mobile-tab-$label'));
      final header = find.byType(MobileThreadHeader);
      final panel = find.byKey(const ValueKey('thread-panel'));
      final detail = find.byKey(const ValueKey('mobile-detail'));
      await tester.tap(find.byKey(const ValueKey('mobile-room-title')));
      await tester.pumpAndSettle();
      expect(controller.inspectorPage.value, ConversationInspectorPage.details);
      expect(find.byKey(const ValueKey('copy-room-id')), findsOneWidget);
      expect(find.byKey(const ValueKey('inspector-toolbar')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('room-info-members')));
      await tester.pumpAndSettle();
      expect(controller.inspectorPage.value, ConversationInspectorPage.members);
      await tester.tap(rail('Back to room details'));
      await tester.pumpAndSettle();
      await tester.tap(rail('Back to room'));
      await tester.pumpAndSettle();
      expect(controller.threadSidebarOpen.value, isFalse);
      expect(backend.views, isEmpty);
      await tester.tap(rail('Threads'));
      await tester.pumpAndSettle();
      expect(header, findsOneWidget);
      expect(find.byKey(const ValueKey('inspector-toolbar')), findsNothing);
      expect(tester.getTopLeft(header).dy, tester.getTopLeft(detail).dy);
      final more = rail('Thread options');
      expect(
        tester.getTopLeft(more).dx,
        greaterThanOrEqualTo(tester.getTopRight(panel).dx),
      );
      await tester.tap(more);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sort by creation date'));
      await tester.pumpAndSettle();
      expect(controller.workspace.threadSort, ThreadSort.creationDate);

      await tester.tap(find.byKey(const ValueKey(r'thread-summary-$root')));
      await tester.pump();
      final sub = controller.threadPanel.value!.timelineGeneration;
      backend.views.single.timelines[sub]!.add(
        TimelineBatch(
          subscriptionId: sub,
          sequence: 0,
          messages: [
            for (final id in ['root', 'reply'])
              ChatMessage(
                id: id,
                eventId: '\$$id',
                senderName: 'Peer',
                senderId: '@peer:test',
                body: id,
                timestamp: DateTime(2026),
                threadRootId: id == 'reply' ? r'$root' : null,
              ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Replies to Peer'), findsOneWidget);
      final titleCapsule = find.descendant(
        of: header,
        matching: find.byType(MobileGlassTitle),
      );
      expect(tester.getCenter(titleCapsule).dx, tester.getCenter(panel).dx);
      final original = find.byKey(const ValueKey('thread-original'));
      final reply = find.byKey(const ValueKey('message-body-reply'));
      final gap =
          tester.getTopLeft(reply).dy - tester.getBottomLeft(original).dy;
      expect(
        gap,
        inInclusiveRange(0, 110),
        reason: 'Short threads start under the original message.',
      );
      expect(tester.testTextInput.isVisible, isFalse);
      await controller.navigateToCachedEvent(
        firstRoom,
        r'$reply',
        threadRoot: r'$root',
        searchResult: true,
      );
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 5),
      );
      expect(find.text('Search result').hitTestable(), findsOneWidget);
      controller.clearSearchHighlight();
      await tester.pump();
      await tester.tap(more);
      await tester.pumpAndSettle();
      expect(find.text('Show original in conversation'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Cancel'));
      await tester.pumpAndSettle();

      final field = find.descendant(
        of: panel,
        matching: find.byType(EditableText),
      );
      await tester.tap(field);
      await tester.enterText(field, 'Thread draft');
      await tester.tap(more);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Room details'));
      await tester.pumpAndSettle();
      await tester.tap(rail('Back to thread'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<EditableText>(field).controller.text,
        'Thread draft',
      );
      expect(controller.threadPanel.value!.timelineGeneration, sub);
      await tester.tap(field);
      tester.view.viewInsets = const FakeViewPadding(bottom: 290);
      await tester.pumpAndSettle();
      expect(tester.testTextInput.isVisible, isTrue);
      expect(more, findsNothing);
      expect(
        find.descendant(
          of: header,
          matching: find.bySemanticsLabel('Thread options'),
        ),
        findsOneWidget,
      );
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();

      // A wide iPad can fit the desktop inspector breakpoint, but on iOS the
      // active thread still owns the whole reading pane.
      geometry.value = FoldLayout.empty;
      tester.view.resetViewPadding();
      tester.view.physicalSize = const Size(1366, 1024);
      await tester.pumpAndSettle();
      expect(tester.getSize(panel).width, tester.getSize(detail).width);
      expect(
        tester.widget<EditableText>(field).controller.text,
        'Thread draft',
      );

      // The same timeline must still virtualize and scroll long threads.
      backend.views.single.timelines[sub]!.add(
        TimelineBatch(
          subscriptionId: sub,
          sequence: 1,
          messages: [
            ...controller.threadPanel.value!.timeline.value.messages,
            for (var i = 0; i < 240; i++)
              ChatMessage(
                id: 'r$i',
                eventId: '\$r$i',
                threadRootId: r'$root',
                senderId: '@peer:test',
                senderName: 'Peer',
                body: 'Long thread reply $i',
                timestamp: DateTime(2026),
              ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final rows = find.descendant(
        of: panel,
        matching: find.byType(WindowedTimeline),
      );
      final scroll = tester.widget<WindowedTimeline>(rows).controller;
      expect(scroll.position.maxScrollExtent, greaterThan(0));
      expect(find.byKey(const ValueKey('message-body-r239')), findsOneWidget);
      expect(find.byKey(const ValueKey('message-body-r0')), findsNothing);
      final drag = await tester.startGesture(tester.getCenter(rows));
      await drag.moveBy(const Offset(0, 120));
      await tester.pump();
      await drag.moveBy(const Offset(0, 40));
      await tester.pumpAndSettle();
      expect(
        find.bySemanticsLabel('Thread options').hitTestable(),
        findsNothing,
      );
      expect(field.hitTestable(), findsOneWidget);
      await drag.moveBy(const Offset(0, -60));
      await tester.pumpAndSettle();
      expect(
        find.bySemanticsLabel('Thread options').hitTestable(),
        findsOneWidget,
        reason:
            'offset ${scroll.offset} of ${scroll.position.maxScrollExtent}, header ${tester.getRect(header)}',
      );
      await drag.up();
      await tester.pumpAndSettle();
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('message-body-r0')), findsOneWidget);

      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpAndSettle();
      expect(header, findsOneWidget);
      expect(controller.inspectorCoversMain, isTrue);
      expect(
        tester.widget<EditableText>(field).controller.text,
        'Thread draft',
      );
      await tester.tap(find.bySemanticsLabel('All threads'));
      await tester.pumpAndSettle();
      expect(tester.testTextInput.isVisible, isFalse);
      await tester.tap(find.byKey(const ValueKey(r'thread-summary-$root')));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Thread options'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Show original in conversation'));
      await tester.pump();
      backend.publish(controller, 'root');
      await tester.pumpAndSettle();
      expect(header, findsNothing);
      expect(find.byKey(const ValueKey('message-body-root')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('mobile-room-title')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('room-info-media')));
      await tester.pumpAndSettle();
      expect(controller.inspectorPage.value, ConversationInspectorPage.media);
      await tester.tap(find.bySemanticsLabel('Back to room details'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Back to room'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Threads'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Back to room'));
      await tester.pumpAndSettle();
      expect(header, findsNothing);

      const outer = Size(470, 669);
      tester.view.physicalSize = outer;
      tester.view.viewPadding = const FakeViewPadding(right: 84, bottom: 34);
      geometry.value = FoldLayout(
        viewSize: outer,
        supportsReservedRegions: true,
        hingeStatus: FoldHingeStatus.closed,
        barEdge: FoldBarEdge.right,
        occlusions: const [Rect.fromLTWH(386, 0, 84, 140)],
      );
      await tester.pumpAndSettle();
      final backToChats = rail('Back to chats');
      final headerBack = find.byKey(const ValueKey('back-to-chats'));
      expect(headerBack, findsNothing);
      expect(tester.getTopLeft(backToChats), const Offset(386, 140));
      expect(
        tester.getBottomLeft(backToChats).dy,
        lessThan(tester.getTopLeft(rail('Threads')).dy),
      );
      await tester.tap(find.byKey(const ValueKey('mobile-room-title')));
      await tester.pumpAndSettle();
      expect(backToChats, findsNothing);
      await tester.tap(rail('Back to room'));
      await tester.pumpAndSettle();
      await tester.tap(rail('Threads'));
      await tester.pumpAndSettle();
      expect(backToChats, findsNothing);
      await tester.tap(rail('Back to room'));
      await tester.pumpAndSettle();

      // With space for one side action, Back wins and Threads moves inline.
      tester.view.viewInsets = const FakeViewPadding(bottom: 296);
      await tester.pumpAndSettle();
      expect(backToChats, findsOneWidget);
      expect(headerBack, findsNothing);
      expect(rail('Threads'), findsNothing);
      expect(find.bySemanticsLabel('Threads'), findsOneWidget);
      tester.view.viewInsets = const FakeViewPadding(bottom: 345);
      await tester.pumpAndSettle();
      expect(backToChats.hitTestable(), findsOneWidget);
      expect(headerBack, findsNothing);
      // With the entire usable side strip covered, Back stays reachable.
      tester.view.viewInsets = const FakeViewPadding(bottom: 470);
      await tester.pumpAndSettle();
      expect(backToChats, findsNothing);
      expect(headerBack, findsOneWidget);
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      await tester.tap(backToChats);
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoSearchTextField), findsOneWidget);
      expect(backToChats, findsNothing);
      expect(find.byKey(const ValueKey('message-input')), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox());
      nav.dispose();
      geometry.dispose();
      await settleController(tester, controller.dispose());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );
}
