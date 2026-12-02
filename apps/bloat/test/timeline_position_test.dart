import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/app/scroll_behavior.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/scroll_anchor.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/features/timeline/conversation_view.dart';
import 'package:bloat/features/timeline/timeline_extents.dart';
import 'package:bloat/features/timeline/timeline_layout.dart';

import 'chat_controller_test.dart'
    show ControlledBackend, firstRoom, secondRoom;

class HistoryBackend extends ControlledBackend implements WorkspaceBackend {
  HistoryBackend({
    this.initialWorkspace = const WorkspaceSnapshot(),
    this.rowPrefix = 'row',
    this.initialCount = 120,
  }) {
    for (final room in [firstRoom, secondRoom]) {
      history[room.id] = List.generate(220, (i) => makeMessage(room.id, i));
    }
  }
  @override
  final WorkspaceSnapshot initialWorkspace;
  final String rowPrefix;
  final int initialCount;
  final history = <String, List<ChatMessage>>{};
  final loaded = <String, int>{};
  final subscriptions = <int, String>{};
  final sequences = <int, int>{};
  WorkspaceSnapshot? saved;
  int paginations = 0;
  Completer<void>? paginationGate;
  Object? paginationError;
  bool hiddenOnlyPages = false;

  ChatMessage makeMessage(
    String room,
    int i, {
    String? body,
    MessageKind kind = MessageKind.text,
  }) => ChatMessage(
    id: '$rowPrefix-$room-$i',
    eventId: '\$event-$room-$i',
    senderId: '@peer:test',
    senderName: 'Peer',
    body:
        body ??
        (i % 7 == 0 ? 'Message $i\nA second line\nA third line' : 'Message $i'),
    kind: kind,
    timestamp: DateTime(2026).add(Duration(minutes: i)),
  );

  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async => saved = value;

  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) {
    final result = super.watchTimeline(roomId, subscriptionId);
    subscriptions[subscriptionId] = roomId;
    loaded[roomId] = openedRooms.where((room) => room == roomId).length > 1
        ? 30
        : initialCount;
    scheduleMicrotask(() => publish(roomId));
    return result;
  }

  void publish([String room = '!first:test']) {
    for (final entry in subscriptions.entries) {
      if (entry.value != room) continue;
      final messages = history[room]!;
      timelines[entry.key]!.add(
        TimelineBatch(
          subscriptionId: entry.key,
          sequence: sequences.update(
            entry.key,
            (n) => n + 1,
            ifAbsent: () => 0,
          ),
          messages: messages
              .skip((messages.length - loaded[room]!).clamp(0, messages.length))
              .toList(),
        ),
      );
    }
  }

  @override
  Future<void> closeTimeline(int subscriptionId) async {
    subscriptions.remove(subscriptionId);
  }

  @override
  Future<bool> loadEarlier(int subscriptionId) async {
    final room = subscriptions[subscriptionId]!;
    paginations++;
    await paginationGate?.future;
    if (paginationError case final error?) throw error;
    if (hiddenOnlyPages) return false;
    loaded[room] = (loaded[room]! + 50).clamp(0, 500);
    publish(room);
    return loaded[room]! >= history[room]!.length;
  }

  void append({String? body}) {
    final messages = history[firstRoom.id]!;
    messages.add(makeMessage(firstRoom.id, messages.length, body: body));
    loaded[firstRoom.id] = (loaded[firstRoom.id]! + 1).clamp(0, 500);
    publish();
  }

  void replace(ChatMessage message, String body, MessageKind kind) {
    final messages = history[firstRoom.id]!;
    final i = messages.indexOf(message);
    messages[i] = ChatMessage(
      id: message.id,
      eventId: message.eventId,
      senderId: message.senderId,
      senderName: message.senderName,
      body: body,
      kind: kind,
      timestamp: message.timestamp,
    );
    publish();
  }
}

class TimelineHarness {
  TimelineHarness(this.tester, this.backend)
    : controller = ChatController(backend);
  final WidgetTester tester;
  final HistoryBackend backend;
  final ChatController controller;
  final layout = TimelineLayout();

  Future<void> open() async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1;
    controller.start();
    await controller.selectRoom(firstRoom);
    await tester.pumpWidget(
      BloatApplication(
        theme: bloatTheme(Brightness.light),
        scrollBehavior: const BloatScrollBehavior(),
        home: CupertinoPageScaffold(
          child: ValueListenableBuilder(
            valueListenable: controller.timeline,
            builder: (context, state, _) => ConversationView(
              key: ValueKey(state.room?.id),
              controller: controller,
              state: state,
              layout: layout,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  ScrollPosition get scroll => tester
      .state<ScrollableState>(
        find
            .descendant(
              of: find.byKey(const ValueKey('timeline-viewport')),
              matching: find.byType(Scrollable),
            )
            .first,
      )
      .position;
  Finder body(ChatMessage m) => find.byKey(ValueKey('message-body-${m.id}'));
  double top(ChatMessage m) => tester.getTopLeft(body(m)).dy;
  ChatMessage get visibleAnchor {
    final saved = controller.workspace.scrollAnchors[firstRoom.id];
    if (saved != null) {
      return controller.timeline.value.messages.singleWhere(
        (message) =>
            message.eventId == saved.eventId && saved.eventId != null ||
            message.id == saved.messageId,
      );
    }
    final viewport = tester.getRect(
      find.byKey(const ValueKey('timeline-viewport')),
    );
    return controller.timeline.value.messages.firstWhere(
      (m) =>
          body(m).evaluate().isNotEmpty &&
          tester.getRect(body(m)).bottom > viewport.top + 2,
    );
  }

  Future<void> close() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(controller.dispose);
    layout.dispose();
  }
}

void main() {
  test(
    'scroll layout reuses measurements until geometry or messages change',
    () {
      final messages = HistoryBackend().history[firstRoom.id]!.take(2).toList();
      final first = messages.first, second = messages.last;
      final extents = TimelineExtents()..configure(messages, 'wide', 20);
      extents.record(first.id, 60);
      final measured = extents.prefix;
      expect(measured, [0, 60, 80]);
      extents.configure(messages, 'wide', 20);
      expect(extents.prefix, same(measured));
      extents.configure(messages, 'wide', 30);
      expect(extents.prefix, [0, 60, 90]);

      final edited = first.copyWith(body: 'Edited and wrapped differently');
      final updated = [second, edited];
      extents.configure(updated, 'wide', 30);
      expect(extents.prefix, [0, 30, 60]);
      expect(extents.indexOf(first.id), 1);
      expect(extents.messageFor(first.id), same(edited));
      extents.record(edited.id, 90);
      expect(extents.prefix, [0, 30, 120]);
      extents.configure(updated, 'narrow', 40);
      expect(extents.prefix, [0, 40, 80]);
      extents.configure([edited], 'narrow', 40);
      expect(extents.prefix, [0, 40]);
      expect(extents.messageFor(second.id), isNull);
    },
  );

  void scenario(
    String name,
    Future<void> Function(WidgetTester, TimelineHarness) run,
  ) {
    testWidgets(name, (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final harness = TimelineHarness(tester, HistoryBackend());
      try {
        await harness.open();
        await run(tester, harness);
      } finally {
        await harness.close();
        await tester.pump(const Duration(milliseconds: 300));
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  }

  scenario('hidden-state-only pages are paged past without a request loop', (
    tester,
    h,
  ) async {
    h.backend.hiddenOnlyPages = true;
    h.scroll.jumpTo(h.scroll.maxScrollExtent - h.scroll.viewportDimension / 2);
    await tester.pumpAndSettle();
    // A few pages of memberships or folded reactions are paged past, so the
    // reader need not ask for each one, and then automatic paging stops.
    expect(h.backend.paginations, 5);
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(h.backend.paginations, 5);
    expect(h.controller.timeline.value.loadingEarlier, isFalse);
  });

  scenario(
    'a restoring frame is not reported as read before its content is painted',
    (tester, h) async {
      await h.controller.navigateToEvent(
        firstRoom,
        h.backend.history[firstRoom.id]!.last.eventId!,
      );
      var hidden = false, visible = false;
      for (var frame = 0; frame < 8; frame++) {
        await tester.pump();
        final content = find.byKey(const ValueKey('timeline-content'));
        if (content.evaluate().isEmpty) continue;
        final opacity = tester.widget<Opacity>(content).opacity;
        if (opacity == 0) {
          hidden = true;
          expect(
            h.controller.visibility.value.messages,
            isEmpty,
            reason:
                'An invisible restore must never start read-receipt exposure.',
          );
        } else {
          visible = true;
        }
      }
      expect(hidden, isTrue);
      expect(visible, isTrue);
      expect(h.controller.visibility.value.messages, isNotEmpty);
    },
  );

  scenario('unpaintable timeline geometry cannot report read exposure', (
    tester,
    h,
  ) async {
    expect(h.controller.visibility.value.messages, isNotEmpty);
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: Transform(
            transform: Matrix4.zero(),
            child: ConversationView(
              controller: h.controller,
              state: h.controller.timeline.value,
              layout: h.layout,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(h.controller.visibility.value.messages, isEmpty);
  });

  scenario(
    'read coverage matches painted row fractions and the jump-button clip',
    (tester, h) async {
      var partial = false;
      for (final pixels in [0.0, 137.5, h.scroll.maxScrollExtent / 2, 0.0]) {
        h.scroll.jumpTo(pixels);
        await tester.pumpAndSettle();
        final viewport = tester.getRect(
          find.byKey(const ValueKey('timeline-viewport')),
        );
        final clip = Rect.fromLTRB(
          viewport.left,
          viewport.top,
          viewport.right,
          viewport.bottom - (pixels > 120 ? 48 : 0),
        );
        final reported = {
          for (final slice in h.controller.visibility.value.messages)
            slice.eventId: slice,
        };
        final expected = <String>{};
        for (final element in find.byType(MessageRow).evaluate()) {
          final row = element.widget as MessageRow;
          final rect = tester.getRect(find.byWidget(row));
          if (!rect.overlaps(clip)) continue;
          final event = row.message.eventId!;
          expected.add(event);
          final from = ((clip.top - rect.top) / rect.height).clamp(0.0, 1.0);
          final to = ((clip.bottom - rect.top) / rect.height).clamp(0.0, 1.0);
          final slice = reported[event];
          expect(slice, isNotNull);
          expect(slice!.from, closeTo(from, .000001));
          expect(slice.to, closeTo(to, .000001));
          partial |= from > 0 || to < 1;
        }
        expect(reported.keys.toSet(), expected);
      }
      expect(partial, isTrue);
    },
  );

  scenario(
    'history prefetch starts before the edge and keeps rows visible while waiting',
    (tester, h) async {
      final gate = h.backend.paginationGate = Completer<void>();
      h.scroll.jumpTo(
        h.scroll.maxScrollExtent - h.scroll.viewportDimension / 2,
      );
      await tester.pump();
      await tester.pump();
      final anchor = h.visibleAnchor, y = h.top(h.visibleAnchor);
      expect(h.backend.paginations, 1);
      expect(h.controller.timeline.value.loadingEarlier, isTrue);
      expect(h.body(anchor).hitTestable(), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 200));
      expect(
        h.backend.paginations,
        1,
        reason: 'Only one page may be in flight.',
      );
      expect(h.body(anchor).hitTestable(), findsOneWidget);
      gate.complete();
      await tester.pumpAndSettle();
      expect(h.top(anchor), closeTo(y, .5));
      expect(h.controller.timeline.value.loadingEarlier, isFalse);
    },
  );

  scenario(
    'a failed automatic history load keeps content and waits for an explicit retry',
    (tester, h) async {
      h.backend.paginationError = const ChatFailure(
        'Offline. Try loading history again.',
      );
      h.scroll.jumpTo(
        h.scroll.maxScrollExtent - h.scroll.viewportDimension / 2,
      );
      await tester.pumpAndSettle();
      expect(h.backend.paginations, 1);
      expect(h.controller.timeline.value.error, contains('Offline'));
      expect(h.body(h.visibleAnchor).hitTestable(), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      expect(h.backend.paginations, 1);
      h.backend.paginationError = null;
      await h.controller.loadEarlier();
      await tester.pumpAndSettle();
      expect(h.backend.paginations, 2);
      expect(h.controller.timeline.value.error, isNull);
    },
  );

  scenario(
    'pagination holds the same visible message at the same screen position',
    (tester, h) async {
      h.scroll.jumpTo(700);
      await tester.pumpAndSettle();
      final anchor = h.visibleAnchor, y = h.top(h.visibleAnchor);
      await h.controller.loadEarlier();
      await tester.pumpAndSettle();
      expect(h.top(anchor), closeTo(y, .5));
      expect(h.backend.paginations, 1);
    },
  );

  scenario(
    'new messages and large edits below the reader preserve the message anchor',
    (tester, h) async {
      h.scroll.jumpTo(500);
      await tester.pumpAndSettle();
      final anchor = h.visibleAnchor, y = h.top(h.visibleAnchor);
      h.backend.append(body: List.filled(35, 'A new tall message').join('\n'));
      await tester.pumpAndSettle();
      expect(h.top(anchor), closeTo(y, .5));
      expect(h.scroll.pixels, greaterThan(500));
      final edited = h.backend.history[firstRoom.id]!.last;
      h.backend.replace(
        edited,
        List.filled(55, 'An edited line').join('\n'),
        MessageKind.text,
      );
      await tester.pumpAndSettle();
      expect(h.top(anchor), closeTo(y, .5));
    },
  );

  scenario(
    'a large user jump during an arrival is not pulled back to the old anchor',
    (tester, h) async {
      h.scroll.jumpTo(450);
      await tester.pumpAndSettle();
      h.backend.append(
        body: List.filled(80, 'Arriving tall content').join('\n'),
      );
      h.scroll.jumpTo(2500);
      await tester.pumpAndSettle();
      expect(h.scroll.pixels, greaterThan(2400));
      expect(
        find.text('Your previous position is outside the available history.'),
        findsNothing,
      );
      expect(h.controller.visibility.value.roomId, firstRoom.id);
    },
  );

  scenario(
    'late decryption, redaction and column reflow keep the reader anchored',
    (tester, h) async {
      h.scroll.jumpTo(550);
      await tester.pumpAndSettle();
      final anchor = h.visibleAnchor, y = h.top(h.visibleAnchor);
      final latest = h.backend.history[firstRoom.id]!.last;
      h.backend.replace(latest, 'Waiting for keys', MessageKind.missingKeys);
      await tester.pumpAndSettle();
      h.backend.replace(
        h.backend.history[firstRoom.id]!.last,
        List.filled(25, 'Decrypted content').join('\n'),
        MessageKind.text,
      );
      await tester.pumpAndSettle();
      expect(h.top(anchor), closeTo(y, .5));
      h.backend.replace(
        h.backend.history[firstRoom.id]!.last,
        'Message removed',
        MessageKind.redacted,
      );
      await tester.pumpAndSettle();
      expect(h.top(anchor), closeTo(y, .5));
      h.layout.resizeUsernameColumn(300);
      await tester.pumpAndSettle();
      expect(h.top(anchor), closeTo(y, .5));
      tester.view.physicalSize = const Size(680, 600);
      await tester.pumpAndSettle();
      expect(h.top(anchor), closeTo(y, .5));
    },
  );

  scenario('room switching restores history beyond the initial page', (
    tester,
    h,
  ) async {
    h.scroll.jumpTo(1700);
    await tester.pumpAndSettle();
    final anchor = h.visibleAnchor, y = h.top(h.visibleAnchor);
    await h.controller.selectRoom(secondRoom);
    await tester.pumpAndSettle();
    expect(h.scroll.pixels, 0);
    await h.controller.selectRoom(firstRoom);
    await tester.pumpAndSettle();
    expect(h.top(anchor), closeTo(y, .5));
    expect(h.backend.paginations, greaterThan(0));
  });

  scenario(
    'live end follows arrivals without creating a saved history position',
    (tester, h) async {
      h.backend.append(body: 'Live arrival');
      await tester.pumpAndSettle();
      expect(h.scroll.pixels, closeTo(0, .1));
      expect(h.controller.workspace.scrollAnchors[firstRoom.id], isNull);
      expect(find.text('Latest messages'), findsNothing);
    },
  );

  scenario('removing the anchored row preserves a visible neighbour', (
    tester,
    h,
  ) async {
    h.scroll.jumpTo(620);
    await tester.pumpAndSettle();
    final removed = h.visibleAnchor;
    final messages = h.controller.timeline.value.messages;
    final neighbour = messages[messages.indexOf(removed) + 1];
    final y = h.top(neighbour);
    h.backend.history[firstRoom.id]!.remove(removed);
    h.backend.publish();
    await tester.pumpAndSettle();
    expect(h.top(neighbour), closeTo(y, .5));
  });

  scenario('an incoming message preserves trackpad momentum during a fling', (
    tester,
    h,
  ) async {
    final point = tester.getCenter(
      find.byKey(const ValueKey('timeline-viewport')),
    );
    final trackpad = await tester.createGesture(
      kind: PointerDeviceKind.trackpad,
    );
    await trackpad.panZoomStart(point);
    await trackpad.panZoomUpdate(
      point,
      pan: const Offset(0, 180),
      timeStamp: const Duration(milliseconds: 32),
    );
    await tester.pump();
    await trackpad.panZoomEnd(timeStamp: const Duration(milliseconds: 48));
    await tester.pump(const Duration(milliseconds: 16));
    h.backend.append(body: 'Arrival during momentum');
    await tester.pump(const Duration(milliseconds: 16));
    final afterArrival = h.scroll.pixels;
    expect(h.scroll.isScrollingNotifier.value, isTrue);
    await tester.pump(const Duration(milliseconds: 48));
    expect(h.scroll.pixels, greaterThan(afterArrival));
    await tester.pumpAndSettle();
  });

  testWidgets(
    'an anchor outside the 500-row window stops loading and explains the missing position',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = HistoryBackend(
        initialCount: 30,
        initialWorkspace: const WorkspaceSnapshot(
          scrollAnchors: {
            '!first:test': ScrollAnchor(
              messageId: 'old-row',
              eventId: r'$not-in-the-tail',
              top: -2,
              pixels: 22000,
            ),
          },
        ),
      );
      backend.history[firstRoom.id] = List.generate(
        900,
        (i) => backend.makeMessage(firstRoom.id, i),
      );
      final h = TimelineHarness(tester, backend);
      try {
        await h.open();
        expect(h.controller.timeline.value.messages.length, 500);
        expect(backend.paginations, 10);
        expect(
          find.text('Your previous position is outside the available history.'),
          findsOneWidget,
        );
        expect(find.byType(BloatActivityIndicator), findsNothing);
      } finally {
        await h.close();
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'restart resolves a stable event ID after row IDs and the live tail change',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final first = TimelineHarness(tester, HistoryBackend());
      late WorkspaceSnapshot saved;
      late String event;
      late double y;
      try {
        await first.open();
        first.scroll.jumpTo(1600);
        await tester.pumpAndSettle();
        event = first.visibleAnchor.eventId!;
        y = first.top(first.visibleAnchor);
        await first.controller.flushLocalState();
        saved = first.backend.saved!;
      } finally {
        await first.close();
      }
      final backend = HistoryBackend(
        initialWorkspace: saved,
        rowPrefix: 'rebuilt',
        initialCount: 30,
      );
      backend.history[firstRoom.id]!.addAll(
        List.generate(20, (i) => backend.makeMessage(firstRoom.id, 220 + i)),
      );
      final second = TimelineHarness(tester, backend);
      try {
        await second.open();
        final restored = second.controller.timeline.value.messages.singleWhere(
          (m) => m.eventId == event,
        );
        expect(second.top(restored), closeTo(y, .5));
        expect(backend.paginations, greaterThan(0));
        expect(second.controller.workspace.readProgress, isNotNull);
      } finally {
        await second.close();
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets('deep restoration builds only rows near the viewport', (
    tester,
  ) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final backend = HistoryBackend(
      initialCount: 500,
      initialWorkspace: const WorkspaceSnapshot(
        scrollAnchors: {
          '!first:test': ScrollAnchor(
            messageId: 'row-!first:test-15',
            eventId: r'$event-!first:test-15',
            top: 30,
            pixels: 12500,
          ),
        },
      ),
    );
    backend.history[firstRoom.id] = List.generate(
      500,
      (i) => backend.makeMessage(firstRoom.id, i, body: 'Message $i'),
    );
    final h = TimelineHarness(tester, backend);
    final previous = debugOnRebuildDirtyWidget;
    var built = 0;
    final builtIds = <String>{};
    debugOnRebuildDirtyWidget = (element, once) {
      previous?.call(element, once);
      if (element.widget case final MessageRow row) {
        built++;
        builtIds.add(row.message.id);
      }
    };
    try {
      await h.open();
      final target = find.byWidgetPredicate(
        (widget) =>
            widget is MessageRow &&
            widget.message.eventId == r'$event-!first:test-15',
      );
      final viewport = tester.getRect(
        find.byKey(const ValueKey('timeline-viewport')),
      );
      expect(tester.getTopLeft(target).dy, closeTo(viewport.top + 30, .5));
      expect(
        builtIds.contains('row-!first:test-499'),
        isFalse,
        reason: 'An already-loaded saved anchor must start at its own window, not build the live end first.',
      );
      expect(
        built,
        lessThan(120),
        reason: 'Restoring a distant anchor must not construct the intervening history.',
      );
    } finally {
      debugOnRebuildDirtyWidget = previous;
      await h.close();
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('a large scroll jump constructs only the destination window', (
    tester,
  ) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final backend = HistoryBackend(initialCount: 500);
    backend.history[firstRoom.id] = List.generate(
      500,
      (i) => backend.makeMessage(firstRoom.id, i, body: 'Message $i'),
    );
    final h = TimelineHarness(tester, backend);
    final previous = debugOnRebuildDirtyWidget;
    try {
      await h.open();
      var built = 0;
      debugOnRebuildDirtyWidget = (element, once) {
        previous?.call(element, once);
        if (element.widget is MessageRow) built++;
      };
      h.scroll.jumpTo(8000);
      await tester.pump();
      expect(
        find.byType(MessageRow).hitTestable(),
        findsWidgets,
        reason: 'Scrolling across cached rows must paint the destination in the first frame.',
      );
      expect(
        tester
            .widget<Opacity>(find.byKey(const ValueKey('timeline-content')))
            .opacity,
        1,
      );
      await tester.pumpAndSettle();
      expect(h.scroll.pixels, closeTo(8000, .5));
      final semanticIndices = tester
          .widgetList<IndexedSemantics>(
            find.descendant(
              of: find.byKey(const ValueKey('timeline-viewport')),
              matching: find.byType(IndexedSemantics),
            ),
          )
          .map((widget) => widget.index)
          .toSet();
      for (final row in tester.widgetList<MessageRow>(
        find.byType(MessageRow),
      )) {
        final globalIndex =
            499 -
            backend.history[firstRoom.id]!.indexWhere(
              (m) => m.id == row.message.id,
            );
        expect(
          semanticIndices,
          contains(globalIndex),
          reason: 'Accessibility positions must use absolute message indices after a jump.',
        );
      }
      expect(
        built,
        lessThan(90),
        reason: 'A wheel/scrollbar jump must not lay out every skipped row.',
      );
    } finally {
      debugOnRebuildDirtyWidget = previous;
      await h.close();
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('a deep tall anchor restores its partially read content', (
    tester,
  ) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final backend = HistoryBackend(
      initialCount: 500,
      initialWorkspace: const WorkspaceSnapshot(
        scrollAnchors: {
          '!first:test': ScrollAnchor(
            messageId: 'row-!first:test-15',
            eventId: r'$event-!first:test-15',
            top: -400,
            pixels: 13000,
          ),
        },
      ),
    );
    backend.history[firstRoom.id] = List.generate(
      500,
      (i) => backend.makeMessage(
        firstRoom.id,
        i,
        body: i == 15
            ? List.filled(70, 'A tall message line').join('\n')
            : 'Message $i',
      ),
    );
    final h = TimelineHarness(tester, backend);
    try {
      await h.open();
      final target = find.byWidgetPredicate(
        (widget) =>
            widget is MessageRow &&
            widget.message.eventId == r'$event-!first:test-15',
      );
      expect(target, findsOneWidget);
      final viewport = tester.getRect(
        find.byKey(const ValueKey('timeline-viewport')),
      );
      expect(tester.getTopLeft(target).dy, closeTo(viewport.top - 400, .5));
      expect(tester.getSize(target).height, greaterThan(1400));
    } finally {
      await h.close();
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets(
    'a deep mixed-height window survives reflow, edits and going live',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final backend = HistoryBackend(
        initialCount: 500,
        initialWorkspace: const WorkspaceSnapshot(
          scrollAnchors: {
            '!first:test': ScrollAnchor(
              messageId: 'row-!first:test-15',
              eventId: r'$event-!first:test-15',
              top: 30,
              pixels: 12500,
            ),
          },
        ),
      );
      backend.history[firstRoom.id] = List.generate(
        500,
        (i) => backend.makeMessage(
          firstRoom.id,
          i,
          body: i % 11 == 0
              ? List.filled(35, 'Mixed height line $i').join('\n')
              : 'Message $i',
        ),
      );
      final h = TimelineHarness(tester, backend);
      try {
        await h.open();
        final restored = backend.history[firstRoom.id]![15];
        expect(
          tester.getTopLeft(find.byKey(ValueKey(restored.id)).first).dy -
              tester
                  .getTopLeft(find.byKey(const ValueKey('timeline-viewport')))
                  .dy,
          closeTo(30, .5),
        );
        // Once restored, the first fully visible row becomes the reader's
        // anchor. Wider timestamps can change the height of that neighbour.
        final anchor = h.visibleAnchor;
        final top = h.top(anchor);
        tester.view.physicalSize = const Size(710, 700);
        h.layout.resizeUsernameColumn(190);
        tester.platformDispatcher.textScaleFactorTestValue = 1.4;
        await tester.pumpAndSettle();
        expect(h.top(anchor), closeTo(top, .5));
        backend.replace(
          backend.history[firstRoom.id]![18],
          List.filled(90, 'An edited paragraph').join('\n'),
          MessageKind.text,
        );
        await tester.pumpAndSettle();
        expect(h.top(anchor), closeTo(top, .5));
        await tester.tap(find.text('Latest messages'));
        await tester.pumpAndSettle();
        expect(h.scroll.pixels, closeTo(0, .1));
        expect(find.text('Latest messages'), findsNothing);
        final last = backend.history[firstRoom.id]!.last;
        expect(h.body(last), findsOneWidget);
        expect(
          tester
              .getRect(h.body(last))
              .overlaps(
                tester.getRect(find.byKey(const ValueKey('timeline-viewport'))),
              ),
          isTrue,
        );
      } finally {
        await h.close();
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
