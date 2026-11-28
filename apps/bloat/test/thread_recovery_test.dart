import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_coordinator.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'concurrent_threads_test.dart' show PaneBackend;
import 'notification_coordinator_test.dart' show TestDesktop;
import 'thread_read_coordinator_test.dart' show ThreadReadsFixture;
import 'support/generic_platform.dart';

class FreshReadViews extends ThreadReadsFixture
    implements ConcurrentTimelineBackend {
  FreshReadViews({super.initialWorkspace});
  final views = <ThreadReadsFixture>[];
  @override
  Future<ChatBackend> createTimelineView() async {
    final view = ThreadReadsFixture()..offline = false;
    views.add(view);
    return view;
  }
}

ChatMessage readRow(String id) => ChatMessage(
  id: id,
  eventId: id,
  senderId: '@peer:test',
  senderName: 'Peer',
  body: id,
  timestamp: DateTime(2026),
);

Future<ChatController> openReadPane(
  FreshReadViews backend,
  ChatController main,
  String? focus,
  List<String> events,
) async {
  await main.openThread(backend.current, r'$root', eventId: focus);
  final pane = main.threadPanel.value!;
  backend.views.last.timelines[pane.timelineGeneration]!.add(
    TimelineBatch(
      subscriptionId: pane.timelineGeneration,
      sequence: 0,
      messages: events.map(readRow).toList(),
    ),
  );
  await Future<void>.delayed(Duration.zero);
  return pane;
}

void main() {
  useGenericPlatform();
  test(
    'selecting the same failed thread opens a fresh healthy subscription',
    () async {
      final backend = PaneBackend();
      final main = ChatController(backend);
      addTearDown(main.dispose);
      await main.selectRoom(firstRoom);
      await main.openThread(firstRoom, r'$root');
      final pane = main.threadPanel.value!;
      final view = backend.views.single;
      view.timelines[pane.timelineGeneration]!.addError(
        const ChatFailure('Network failed'),
      );
      expect(pane.timeline.value.error, isNotNull);
      final previous = pane.timelineGeneration;
      main.showThreads();
      await main.openThread(firstRoom, r'$root');
      expect(main.threadPanel.value, same(pane));
      expect(pane.timelineGeneration, greaterThan(previous));
      view.publish(pane, 'Recovered');
      expect(pane.timeline.value.error, isNull);
      expect(pane.timeline.value.messages.single.body, 'Recovered');
    },
  );

  for (final acknowledged in [false, true]) {
    test(
      'pane recreation preserves ${acknowledged ? 'acknowledged' : 'offline pending'} receipt frontier',
      () async {
        final backend = FreshReadViews();
        final main = ChatController(backend)..start();
        try {
          await main.selectRoom(backend.current);
          var pane = await openReadPane(backend, main, r'$newer', [
            r'$root',
            r'$older',
            r'$newer',
          ]);
          pane.recordThreadRead(backend.current.id, r'$root', r'$newer');
          final key = conversationKey(backend.current.id, r'$root');
          if (acknowledged) {
            main.acknowledgeThreadRead(key, main.threadReads.value[key]!);
          }
          await main.closeThread();
          pane = await openReadPane(backend, main, r'$older', [
            r'$root',
            r'$older',
            r'$newer',
          ]);
          pane.recordThreadRead(backend.current.id, r'$root', r'$older');
          if (acknowledged) {
            expect(main.threadReads.value, isEmpty);
          } else {
            expect(main.threadReads.value[key]!.eventId, r'$newer');
            await main.flushLocalStateChecked();
            expect(backend.saved!.threadReads[key]!.eventId, r'$newer');
          }
          // A fresh live tail must still be allowed to advance beyond an older
          // frontier that has fallen outside its bounded window.
          await main.closeThread();
          pane = await openReadPane(backend, main, null, [
            r'$root',
            r'$latest',
          ]);
          pane.recordThreadRead(backend.current.id, r'$root', r'$latest');
          expect(main.threadReads.value[key]!.eventId, r'$latest');
        } finally {
          await main.dispose();
          await backend.roomStream.close();
          for (final view in backend.views) {
            await view.roomStream.close();
          }
        }
      },
    );
  }

  for (final acknowledged in [false, true]) {
    test(
      'a restored ${acknowledged ? 'already acknowledged' : 'pending'} frontier cannot be replaced by disjoint older context',
      () async {
        final key = conversationKey('!restored:test', r'$root');
        final backend = FreshReadViews(
          initialWorkspace: WorkspaceSnapshot(
            threadReads: {
              key: const ThreadReadPosition(
                '!restored:test',
                r'$root',
                r'$newer',
              ),
            },
          ),
        );
        backend.current = const ChatRoom(
          id: '!restored:test',
          name: 'Restored',
        );
        final main = ChatController(backend)..start();
        try {
          if (acknowledged) {
            main.acknowledgeThreadRead(key, main.threadReads.value[key]!);
          }
          await main.selectRoom(backend.current);
          final pane = await openReadPane(backend, main, r'$older', [
            r'$root',
            r'$older',
          ]);
          pane.recordThreadRead(backend.current.id, r'$root', r'$older');
          if (acknowledged) {
            expect(main.threadReads.value, isEmpty);
          } else {
            expect(main.threadReads.value[key]!.eventId, r'$newer');
          }
        } finally {
          await main.dispose();
          await backend.roomStream.close();
          for (final view in backend.views) {
            await view.roomStream.close();
          }
        }
      },
    );
  }

  test(
    'the read coordinator never sends a second older receipt after reopening',
    () async {
      final backend = FreshReadViews()..offline = false;
      final main = ChatController(backend)..start();
      main.connection.value = ConnectionStatus.online;
      final desktop = TestDesktop()
        ..current = const DesktopStatus(permission: 'denied', focused: true);
      final reads = ReadCoordinator(main, desktop: desktop);
      try {
        await main.selectRoom(backend.current);
        await reads.start();
        var pane = await openReadPane(backend, main, r'$newer', [
          r'$root',
          r'$older',
          r'$newer',
        ]);
        pane.recordThreadRead(backend.current.id, r'$root', r'$newer');
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(backend.threadCalls.map((c) => c.$3), [r'$newer']);
        await main.closeThread();
        pane = await openReadPane(backend, main, r'$older', [
          r'$root',
          r'$older',
          r'$newer',
        ]);
        pane.recordThreadRead(backend.current.id, r'$root', r'$older');
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(backend.threadCalls.map((c) => c.$3), [r'$newer']);
      } finally {
        await reads.dispose();
        await main.dispose();
        await backend.roomStream.close();
        for (final view in backend.views) {
          await view.roomStream.close();
        }
        await desktop.eventStream.close();
      }
    },
  );
}
