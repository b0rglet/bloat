import 'dart:async';

import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/conversation_cache.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/scroll_anchor.dart';
import 'package:bloat/features/timeline/cached_conversation_view.dart';
import 'package:bloat/features/timeline/timeline_layout.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart';
import 'concurrent_threads_test.dart';
import 'thread_panes_test.dart' show settleController;
import 'support/generic_platform.dart';

ChatMessage message(
  String id,
  String body, {
  String? thread,
  String? formatted,
}) => ChatMessage(
  id: id,
  eventId: id,
  body: body,
  formattedBody: formatted,
  senderId: '@peer:test',
  senderName: 'Peer',
  timestamp: DateTime(2026),
  threadRootId: thread,
);

class _PausedHistory extends PaneBackend {
  final page = Completer<bool>();
  int loads = 0;
  @override
  Future<bool> loadEarlier(int subscriptionId) {
    loads++;
    return page.future;
  }
}

void main() {
  useGenericPlatform();
  test('one budget evicts the least recently used window across accounts', () {
    final cache = ConversationCache();
    final alice = Object(), bob = Object();
    TimelineState window(String body, {String? focus, String? thread}) =>
        TimelineState(
          room: firstRoom,
          focusEventId: focus,
          threadRootId: thread,
          messages: [message('event', body, thread: thread)],
        );
    cache.store(alice, window('first'));
    final cost = cache.estimatedBytes;
    cache.maxBytes = cost * 2 + 128;
    cache.store(bob, window('other'));
    expect(cache.lookup(alice, firstRoom.id, null)!.single.body, 'first');
    cache.store(alice, window('reply', thread: 'root'));
    expect(cache.lookup(bob, firstRoom.id, null), isNull);
    expect(cache.lookup(alice, firstRoom.id, null)!.single.body, 'first');
    expect(cache.lookup(alice, firstRoom.id, 'root')!.single.body, 'reply');
    cache.store(bob, window('x' * 100000));
    expect(cache.lookup(bob, firstRoom.id, null), isNull);
    expect(cache.lookup(alice, firstRoom.id, 'root'), isNotNull);
    cache.maxBytes = cost;
    expect(cache.estimatedBytes, lessThanOrEqualTo(cost));
    cache.store(alice, window('first'));
    cache.maxBytes = 0;
    expect(cache.estimatedBytes, 0);
    cache.store(bob, window('other'));
    expect(cache.lookup(bob, firstRoom.id, null), isNull);
    cache.dispose();
  });

  test('history, membership and account lifetime constrain snapshot reuse', () {
    final cache = ConversationCache(), a = Object(), b = Object();
    final state = TimelineState(
      room: firstRoom,
      focusEventId: 'old',
      messages: [message('old', 'History')],
    );
    cache.store(a, state);
    expect(cache.lookup(a, firstRoom.id, null), isNull);
    expect(cache.lookup(a, firstRoom.id, null, focus: 'elsewhere'), isNull);
    expect(cache.lookup(a, firstRoom.id, null, focus: 'old'), isNotNull);
    expect(cache.lookup(b, firstRoom.id, null, focus: 'old'), isNull);
    cache.store(b, state);
    cache.retainRooms(a, {secondRoom.id});
    expect(cache.lookup(a, firstRoom.id, null, focus: 'old'), isNull);
    expect(cache.lookup(b, firstRoom.id, null, focus: 'old'), isNotNull);
    cache.forgetAccount(b);
    expect(cache.estimatedBytes, 0);
    cache.dispose();
  });

  test('each limit keeps live rooms for its size, shared by accounts', () {
    expect(
      {
        for (final limit in ConversationCacheLimit.values)
          limit.label: limit.warmRooms,
      },
      {
        'Off': 3,
        '64 MiB': 3,
        '256 MiB': 3,
        '512 MiB': 5,
        '1 GiB': 10,
        '2 GiB': 20,
        '3 GiB': 30,
        '5 GiB': 50,
      },
    );
    expect(ConversationCacheLimit.gib1.warmRoomsPerAccount(1), 10);
    expect(ConversationCacheLimit.gib1.warmRoomsPerAccount(2), 5);
    // Each account keeps three, even when that exceeds an even share.
    expect(ConversationCacheLimit.gib1.warmRoomsPerAccount(4), 3);
    expect(ConversationCacheLimit.off.warmRoomsPerAccount(2), 3);
    expect(ConversationCacheLimit.gib5.warmRoomsPerAccount(3), 16);
    expect(ConversationCacheLimit.gib5.warmRoomsPerAccount(0), 50);
  });

  test('legacy preferences use 1 GiB and every cache setting round trips', () {
    expect(
      AppearancePreferences.fromJson({}).conversationCacheLimit,
      ConversationCacheLimit.gib1,
    );
    for (final limit in ConversationCacheLimit.values) {
      final prefs = const AppearancePreferences().copyWith(
        conversationCacheLimit: limit,
      );
      expect(
        AppearancePreferences.fromJson(prefs.toJson()).conversationCacheLimit,
        limit,
      );
    }
  });

  genericTestWidgets(
    'cached history opens at the saved message and declines unrelated targets',
    (tester) async {
      final backend = PaneBackend();
      final chat = ChatController(backend)..start();
      final layout = TimelineLayout();
      await chat.selectRoom(firstRoom);
      backend.timelines[chat.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: chat.timelineGeneration,
          sequence: 0,
          messages: [
            for (var i = 0; i < 180; i++) message('id-$i', 'Message $i'),
          ],
        ),
      );
      chat.saveScrollAnchor(
        firstRoom.id,
        const ScrollAnchor(
          messageId: 'id-70',
          eventId: 'id-70',
          top: 18,
          pixels: 1000,
        ),
      );
      await chat.selectRoom(secondRoom);
      Future<void> preview(String? focus) => tester.pumpWidget(
        BloatApplication(
          home: SizedBox.expand(
            child: CachedConversationView(
              controller: chat,
              layout: layout,
              room: firstRoom.id,
              focus: focus,
            ),
          ),
        ),
      );
      await preview(null);
      await tester.pump();
      expect(find.text('Message 70'), findsOneWidget);
      expect(tester.getTopLeft(find.text('Message 70')).dy, closeTo(18, 16));
      await preview('unrelated');
      await tester.pump();
      expect(find.text('Message 70'), findsNothing);
      expect(find.byType(BloatActivityIndicator), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await settleController(tester, chat.dispose());
      layout.dispose();
    },
  );

  genericTestWidgets(
    'return paints the room and thread before either live timeline is ready',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = PaneBackend();
      final chat = ChatController(backend)..start();
      await chat.selectRoom(firstRoom);
      backend.publish(chat, 'Original room content');
      await chat.openThread(firstRoom, 'root');
      final old = chat.threadPanel.value!;
      final starting = [
        message(
          'root',
          'Secret thread topic',
          formatted: '<span data-mx-spoiler>Secret thread topic</span>',
        ),
        message('reply', 'Old reply', thread: 'root'),
      ];
      backend.views.single.timelines[old.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: old.timelineGeneration,
          sequence: 0,
          messages: starting,
        ),
      );
      await tester.pumpWidget(
        BloatApplication(
          home: DesktopShell(
            controller: chat,
            onLogout: () async {},
            onToggleTheme: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      await settleController(tester, chat.selectRoom(secondRoom));
      backend.publish(chat, 'Second room');
      await tester.pumpAndSettle();
      expect(find.text('Old reply'), findsNothing);
      final close = backend.closeGates[chat.timelineGeneration] =
          Completer<void>();
      final create = backend.createGate = Completer<ChatBackend>();
      final restoring = chat.selectRoom(firstRoom);
      await tester.pump();
      expect(find.text('Original room content'), findsOneWidget);
      expect(find.text('Secret thread topic'), findsNothing);
      expect(find.text('Spoiler'), findsOneWidget);
      expect(find.text('Old reply'), findsOneWidget);
      expect(chat.timeline.value.messages, isEmpty);
      expect(chat.visibility.value.messages, isEmpty);
      expect(chat.threadPanel.value, isNull);
      close.complete();
      final view = _PausedHistory();
      create.complete(view);
      await settleController(tester, restoring);
      final pane = chat.threadPanel.value!;
      expect(pane.timeline.value.messages, isEmpty);
      expect(pane.visibility.value.messages, isEmpty);
      expect(find.text('Old reply'), findsOneWidget);
      backend.publish(chat, 'Updated room content');
      final stream = view.timelines[pane.timelineGeneration]!;
      stream.add(
        TimelineBatch(
          subscriptionId: pane.timelineGeneration,
          sequence: 0,
          messages: [starting.first],
        ),
      );
      await tester.pump();
      expect(find.text('Updated room content'), findsOneWidget);
      expect(find.text('Old reply'), findsOneWidget);
      expect(pane.visibility.value.messages, isEmpty);
      expect(pane.supplementalVisibility.value.messages, isEmpty);
      stream.add(
        TimelineBatch(
          subscriptionId: pane.timelineGeneration,
          sequence: 1,
          messages: [
            starting.first,
            message('reply', 'Edited reply', thread: 'root'),
          ],
        ),
      );
      view.page.complete(false);
      await tester.pumpAndSettle();
      expect(find.text('Old reply'), findsNothing);
      expect(find.text('Edited reply'), findsOneWidget);
      // The return refills the reader's window with one page. The pane is not
      // full, so automatic paging tries a few more pages that add nothing,
      // but never replays the eager backfill of a first visit.
      expect(view.loads, 5);
      await tester.pumpWidget(const SizedBox());
      await settleController(tester, chat.dispose());
      expect(chat.conversationCache.estimatedBytes, 0);
    },
  );
}
