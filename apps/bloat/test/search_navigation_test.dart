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

void main() {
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
        expect(main.timeline.value.focusEventId, '\$event-$target');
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
