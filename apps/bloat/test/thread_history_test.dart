import 'dart:async';

import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/event_navigation_backend.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart';
import 'concurrent_threads_test.dart';

ChatMessage threadMessage(String id) => ChatMessage(
  id: id,
  eventId: id,
  threadRootId: id == r'$root' ? null : r'$root',
  senderId: '@peer:test',
  senderName: 'Peer',
  body: id,
  timestamp: DateTime(2026),
);

class HistoryView extends PaneBackend {
  int calls = 0;
  bool fail = false;
  Completer<void>? gate;
  @override
  Future<bool> loadEarlier(int subscriptionId) async {
    calls++;
    if (fail) throw const ChatFailure('History unavailable');
    if (gate != null) await gate!.future;
    final stream = timelines[subscriptionId]!;
    if (!stream.isClosed) {
      stream.add(
        TimelineBatch(
          subscriptionId: subscriptionId,
          sequence: calls,
          messages: [
            threadMessage(r'$root'),
            if (calls > 1) threadMessage(r'$oldest'),
            threadMessage(r'$older'),
            threadMessage(r'$latest'),
          ],
        ),
      );
    }
    return calls > 1;
  }
}

class HistoryBackend extends PaneBackend {
  final view = HistoryView();
  @override
  Future<ChatBackend> createTimelineView() async => view;
}

class WindowHistoryView extends PaneBackend implements EventNavigationBackend {
  final targets = <String?>[];
  @override
  Stream<TimelineBatch> watchThread(
    String room,
    int sub,
    String root, {
    String? eventId,
  }) {
    targets.add(eventId);
    return super.watchThread(room, sub, root, eventId: eventId);
  }

  @override
  Stream<TimelineBatch> watchEvent(String room, int sub, String event) =>
      watchTimeline(room, sub);
  @override
  Future<bool> loadNewer(int sub) async => true;
  @override
  Future<MessageLocation> resolveMessageLink(String link) async =>
      throw UnimplementedError();
}

class WindowHistoryBackend extends PaneBackend {
  final view = WindowHistoryView();
  @override
  Future<ChatBackend> createTimelineView() async => view;
}

/// Three pages of history. Its first page starts a prefetch as the view
/// would, after the page completes and before the fill pages again.
class PrefetchingHistoryView extends PaneBackend {
  int calls = 0;
  ChatController? pane;
  final prefetch = Completer<void>();
  @override
  Future<bool> loadEarlier(int subscriptionId) async {
    final call = ++calls;
    if (call == 2) await prefetch.future;
    final stream = timelines[subscriptionId]!;
    if (!stream.isClosed) {
      stream.add(
        TimelineBatch(
          subscriptionId: subscriptionId,
          sequence: call,
          messages: [
            threadMessage(r'$root'),
            if (call >= 3) threadMessage(r'$oldest'),
            threadMessage(r'$older'),
            threadMessage(r'$latest'),
          ],
        ),
      );
    }
    if (call == 1) Timer.run(() => unawaited(pane!.loadEarlier()));
    return call >= 3;
  }
}

class PrefetchingHistoryBackend extends PaneBackend {
  final view = PrefetchingHistoryView();
  @override
  Future<ChatBackend> createTimelineView() async => view;
}

Future<void> waitFor(bool Function() ready) async {
  final end = DateTime.now().add(const Duration(seconds: 2));
  while (!ready() && DateTime.now().isBefore(end)) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  expect(ready(), isTrue);
}

Future<ChatController> openHistory(HistoryBackend backend) async {
  final main = ChatController(backend)..start();
  await main.selectRoom(firstRoom);
  backend.publish(main, 'Main room');
  await main.openThread(firstRoom, r'$root');
  final pane = main.threadPanel.value!;
  backend.view.timelines[pane.timelineGeneration]!.add(
    TimelineBatch(
      subscriptionId: pane.timelineGeneration,
      sequence: 0,
      messages: [threadMessage(r'$root'), threadMessage(r'$latest')],
    ),
  );
  await Future<void>.delayed(Duration.zero);
  return main;
}

void main() {
  test('a full thread window advances through SDK event context without replacing the room', () async {
    final backend = WindowHistoryBackend();
    final main = ChatController(backend)..start();
    await main.selectRoom(firstRoom);
    backend.publish(main, 'Main room');
    await main.openThread(firstRoom, r'$root');
    final pane = main.threadPanel.value!,
        oldGeneration = main.timelineGeneration;
    final generation = pane.timelineGeneration;
    backend.view.timelines[generation]!.add(
      TimelineBatch(
        subscriptionId: generation,
        sequence: 0,
        messages: [
          threadMessage(r'$root'),
          ...List.generate(499, (i) => threadMessage('reply-$i')),
        ],
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(pane.timeline.value.canLoadEarlier, isTrue);
    await pane.loadEarlier();
    expect(backend.view.targets, [null, 'reply-0']);
    expect(pane.timeline.value.preservePosition, isTrue);
    expect(pane.timeline.value.threadRootId, r'$root');
    expect(main.timelineGeneration, oldGeneration);
    expect(main.timeline.value.messages.single.body, 'Main room');
    await main.dispose();
  });

  test(
    'opening a thread fetches every available history page automatically',
    () async {
      final backend = HistoryBackend();
      final main = await openHistory(backend);
      try {
        final pane = main.threadPanel.value!;
        await waitFor(() => !pane.timeline.value.canLoadEarlier);
        expect(backend.view.calls, 2);
        expect(pane.timeline.value.messages.map((m) => m.eventId), [
          r'$root',
          r'$oldest',
          r'$older',
          r'$latest',
        ]);
        expect(main.timeline.value.messages.single.body, 'Main room');
        expect(main.visibility.value.messages, isEmpty);
        expect(pane.visibility.value.messages, isEmpty);
      } finally {
        await main.dispose();
      }
    },
  );

  test(
    'a page already loading, such as a scroll prefetch, does not end the fill',
    () async {
      final backend = PrefetchingHistoryBackend();
      final main = ChatController(backend)..start();
      try {
        await main.selectRoom(firstRoom);
        backend.publish(main, 'Main room');
        await main.openThread(firstRoom, r'$root');
        final pane = backend.view.pane = main.threadPanel.value!;
        backend.view.timelines[pane.timelineGeneration]!.add(
          TimelineBatch(
            subscriptionId: pane.timelineGeneration,
            sequence: 0,
            messages: [threadMessage(r'$root'), threadMessage(r'$latest')],
          ),
        );
        // The fill's first page lays out new rows; the view prefetches the
        // next page before the fill checks again.
        await waitFor(() => backend.view.calls == 2);
        expect(pane.timeline.value.loadingEarlier, isTrue);
        backend.view.prefetch.complete();
        // The fill waited for that page and then paged to the start.
        await waitFor(() => !pane.timeline.value.canLoadEarlier);
        expect(backend.view.calls, 3);
        expect(
          pane.timeline.value.messages.any((m) => m.eventId == r'$oldest'),
          isTrue,
        );
      } finally {
        if (!backend.view.prefetch.isCompleted) {
          backend.view.prefetch.complete();
        }
        await main.dispose();
      }
    },
  );

  test('closing a thread cancels background history continuation', () async {
    final backend = HistoryBackend();
    final gate = backend.view.gate = Completer<void>();
    final main = await openHistory(backend);
    try {
      await waitFor(() => backend.view.calls == 1);
      await main.closeThread();
      gate.complete();
      await Future<void>.delayed(Duration.zero);
      expect(backend.view.calls, 1);
      expect(main.threadPanel.value, isNull);
      expect(main.timeline.value.messages.single.body, 'Main room');
    } finally {
      if (!gate.isCompleted) gate.complete();
      await main.dispose();
    }
  });

  test(
    'failed background history retains replies and permits a manual retry',
    () async {
      final backend = HistoryBackend();
      backend.view.fail = true;
      final main = await openHistory(backend);
      try {
        final pane = main.threadPanel.value!;
        await waitFor(() => pane.timeline.value.error != null);
        expect(pane.timeline.value.messages.last.eventId, r'$latest');
        expect(pane.timeline.value.loadingEarlier, isFalse);
        backend.view.fail = false;
        await pane.loadEarlier();
        expect(pane.timeline.value.error, isNull);
        expect(
          pane.timeline.value.messages.any((m) => m.eventId == r'$oldest'),
          isTrue,
        );
      } finally {
        await main.dispose();
      }
    },
  );
}
