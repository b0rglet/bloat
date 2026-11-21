import 'dart:async';

import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/maintenance_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/platform/desktop_shortcuts.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart';
import 'concurrent_threads_test.dart';
import 'event_navigation_test.dart' show NavigationBackend;
import 'support/glass_finders.dart';
import 'thread_panes_test.dart' show settleController;

class SearchNavigationBackend extends NavigationBackend
    implements CachedSearchBackend, ConcurrentTimelineBackend {
  int target = 147;
  @override
  Future<ChatBackend> createTimelineView() async => PaneBackend();
  @override
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
    bool oldestFirst = false,
  }) => Stream.value(
    CachedSearchSnapshot(
      results: [
        CachedMessageMatch(
          roomId: firstRoom.id,
          roomName: firstRoom.name,
          eventId: '\$event-$target',
          senderId: '@peer:test',
          body: 'Selected search result',
          timestamp: DateTime(2026),
        ),
      ],
      scannedEvents: 620,
      scannedRooms: 1,
      complete: true,
      limited: false,
    ),
  );

  @override
  Stream<TimelineBatch> watchEvent(
    String room,
    int subscription,
    String event,
  ) {
    focused.add((room, subscription, event));
    final events = StreamController<TimelineBatch>();
    timelines[subscription] = events;
    final stream = events.stream;
    scheduleMicrotask(
      () => timelines[subscription]!.add(
        TimelineBatch(
          subscriptionId: subscription,
          sequence: 0,
          messages: history
              .take(500)
              .map(
                (m) => ChatMessage(
                  id: m.id,
                  eventId: m.eventId,
                  senderId: m.senderId,
                  senderName: m.senderName,
                  body: int.parse(m.id.substring(4)) % 9 == 0
                      ? List.filled(25, m.body).join('\n')
                      : m.body,
                  timestamp: m.timestamp,
                ),
              )
              .toList(),
        ),
      ),
    );
    return stream;
  }
}

class ThreadResultBackend extends PaneBackend implements CachedSearchBackend {
  final view = ThreadResultView();
  @override
  Stream<TimelineBatch> watchTimeline(String room, int sub) => Stream.value(
    TimelineBatch(
      subscriptionId: sub,
      sequence: 0,
      messages: [
        ChatMessage(
          id: 'recent',
          eventId: r'$recent',
          body: 'Recent main conversation',
          senderId: '@peer:test',
          senderName: 'Peer',
          timestamp: DateTime(2026),
        ),
      ],
    ),
  );
  @override
  Future<ChatBackend> createTimelineView() async => view;
  @override
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
    bool oldestFirst = false,
  }) => Stream.value(
    CachedSearchSnapshot(
      results: [
        CachedMessageMatch(
          roomId: secondRoom.id,
          roomName: secondRoom.name,
          eventId: r'$old-reply',
          threadRoot: r'$old-thread',
          senderId: '@peer:test',
          body: 'A hit inside an old thread',
          timestamp: DateTime(2025),
        ),
      ],
      scannedEvents: 10000,
      scannedRooms: 2,
      complete: true,
      limited: false,
    ),
  );
}

class ThreadResultView extends PaneBackend {
  final opened = <(String, String, String?)>[];
  @override
  Stream<TimelineBatch> watchThread(
    String room,
    int sub,
    String root, {
    String? eventId,
  }) {
    opened.add((room, root, eventId));
    return Stream.value(
      TimelineBatch(
        subscriptionId: sub,
        sequence: 0,
        messages: List.generate(
          60,
          (i) => ChatMessage(
            id: 'row-$i',
            eventId: i == 17 ? eventId : '\$reply-$i',
            threadRootId: root,
            senderName: 'Peer',
            senderId: '@peer:test',
            body: 'Thread reply $i',
            timestamp: DateTime(2025),
          ),
        ),
      ),
    );
  }
}

void main() {
  testWidgets(
    'clicking a cross-room thread hit highlights the exact reply in the inspector',
    (tester) async {
      tester.view.physicalSize = const Size(1250, 820);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = ThreadResultBackend();
      final main = ChatController(backend)..start();
      await main.selectRoom(firstRoom);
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
      await tester.tap(
        findGlassTooltip('Search messages (${desktopShortcutLabel('F')})'),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('All rooms'));
      await tester.enterText(
        find.byKey(const ValueKey('cached-search-query')),
        'old thread',
      );
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump();
      await tester.tap(find.text('A hit inside an old thread'));
      await tester.pumpAndSettle();
      expect(main.selection.value?.id, secondRoom.id);
      expect(backend.view.opened, [
        (secondRoom.id, r'$old-thread', r'$old-reply'),
      ]);
      final target = find.byKey(const ValueKey(r'target-message-$old-reply'));
      expect(target.hitTestable(), findsOneWidget);
      expect(
        find.descendant(of: target, matching: find.text('Search result')),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 10));
      expect(find.text('Search result').hitTestable(), findsOneWidget);
      await tester.tap(findGlassTooltip('Clear search highlight'));
      await tester.pumpAndSettle();
      expect(find.text('Search result'), findsNothing);
      expect(
        main.threadPanel.value?.timeline.value.focusEventId,
        r'$old-reply',
      );
      await tester.pumpWidget(const SizedBox());
      await settleController(tester, main.dispose());
    },
  );
  for (final target in [0, 147, 499]) {
    testWidgets(
      'search click reveals exact result $target through a covered inspector',
      (tester) async {
        tester.view.physicalSize = const Size(1060, 820);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final backend = SearchNavigationBackend()..target = target;
        final main = ChatController(backend)..start();
        await main.selectRoom(target == 147 ? secondRoom : firstRoom);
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
        await tester.tap(
          findGlassTooltip('Search messages (${desktopShortcutLabel('F')})'),
        );
        await tester.pumpAndSettle();
        if (target == 147) {
          await tester.tap(find.text('All rooms'));
          await tester.pump();
        }
        // A room inspector can stay open under the modal search.
        main.showThreads();
        await tester.pump();
        expect(main.inspectorCoversMain, isTrue);
        await tester.enterText(
          find.byKey(const ValueKey('cached-search-query')),
          'Selected',
        );
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();
        await tester.tap(find.text('Selected search result'));
        await tester.pumpAndSettle();
        expect(main.threadSidebarOpen.value, isFalse);
        if (target == 499) {
          expect(backend.focused, isEmpty);
          expect(main.messageReveal.value?.eventId, '\$event-$target');
        } else {
          expect(main.timeline.value.focusEventId, '\$event-$target');
        }
        final viewport = tester.getRect(
          find.byKey(const ValueKey('timeline-viewport')),
        );
        final row = tester.getRect(
          find.byKey(ValueKey('target-message-\$event-$target')),
        );
        expect(row.overlaps(viewport), isTrue);
        expect(row.top, lessThan(viewport.bottom - 20));
        expect(row.bottom, greaterThan(viewport.top + 20));
        final content = tester.widget<Opacity>(
          find.byKey(const ValueKey('timeline-content')),
        );
        expect(content.opacity, 1);
        final indicator = find.text('Search result');
        await tester.pump(const Duration(seconds: 10));
        expect(indicator, findsOneWidget);
        expect(
          tester
              .widget<ColoredBox>(
                find.byKey(ValueKey('target-message-\$event-$target')),
              )
              .color,
          BloatTheme.of(tester.element(indicator)).colors.selection,
        );
        if (target == 147) {
          await main.returnToLive();
        } else if (target == 499) {
          await main.navigateToCachedEvent(
            firstRoom,
            r'$event-498',
            searchResult: true,
          );
          await tester.pumpAndSettle();
          expect(indicator, findsOneWidget);
          expect(
            find.descendant(
              of: find.byKey(const ValueKey(r'target-message-$event-498')),
              matching: indicator,
            ),
            findsOneWidget,
          );
          await tester.tap(findGlassTooltip('Clear search highlight'));
        } else {
          await main.selectRoom(secondRoom);
        }
        await tester.pumpAndSettle();
        expect(indicator, findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        await settleController(tester, main.dispose());
      },
    );
  }

  test(
    'a delayed cross-room thread selection cannot override newer navigation',
    () async {
      final backend = PaneBackend();
      final main = ChatController(backend)..start();
      await main.selectRoom(secondRoom);
      final gate = Completer<void>();
      backend.closeGates[main.timelineGeneration] = gate;
      final stale = main.openThread(firstRoom, r'$old-root');
      await Future<void>.delayed(Duration.zero);
      await main.navigateToEvent(firstRoom, r'$new-target');
      gate.complete();
      await stale;
      expect(main.threadPanel.value, isNull);
      expect(main.threadSidebarOpen.value, isFalse);
      expect(main.timeline.value.focusEventId, r'$new-target');
      await main.dispose();
    },
  );
}
