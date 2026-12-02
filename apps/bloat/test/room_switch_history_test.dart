import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/timeline/conversation_view.dart';
import 'package:bloat/features/timeline/timeline_layout.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'timeline_position_test.dart' show HistoryBackend;

void main() {
  late ChatController controller;
  late TimelineLayout layout;

  Future<void> show(WidgetTester tester, HistoryBackend backend) async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    controller = ChatController(backend)..start();
    layout = TimelineLayout();
    await controller.selectRoom(firstRoom);
    await tester.pumpWidget(
      BloatApplication(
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
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(controller.dispose);
    layout.dispose();
  }

  final earlier = find.text('Load earlier messages').hitTestable();
  final rows = find.byType(MessageRow).hitTestable();
  final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);

  testWidgets(
    'rapid room switches paint cached messages without flashing the history action',
    (tester) async {
      final gate = Completer<void>();
      final backend = HistoryBackend(initialCount: 3)..paginationGate = gate;
      try {
        await show(tester, backend);
        for (final room in [firstRoom, secondRoom, firstRoom, secondRoom]) {
          await controller.selectRoom(room);
          // Inspect individual frames: settling the whole switch hides the flash.
          for (var frame = 0; frame < 4; frame++) {
            await tester.pump(const Duration(milliseconds: 16));
            expect(earlier, findsNothing);
          }
          expect(
            rows,
            findsWidgets,
            reason: 'Cached messages must not wait for the history control.',
          );
          expect(controller.timeline.value.room!.id, room.id);
        }
        gate.complete();
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      } finally {
        if (!gate.isCompleted) gate.complete();
        await close(tester);
      }
    },
    variant: macOS,
  );

  testWidgets(
    'manual history remains available after a filtered page without shifting messages',
    (tester) async {
      final backend = HistoryBackend(initialCount: 3)..hiddenOnlyPages = true;
      try {
        await show(tester, backend);
        await tester.pump();
        await tester.pump();
        expect(rows, findsWidgets);
        expect(earlier, findsNothing);
        final message = controller.timeline.value.messages.last;
        final body = find.byKey(ValueKey('message-body-${message.id}'));
        final before = tester.getRect(body);
        // Automatic paging passes a few filtered pages, then offers manual
        // history.
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 250));
        expect(backend.paginations, 5);
        expect(earlier, findsOneWidget);
        expect(tester.getRect(body), before);
        await tester.tap(earlier);
        await tester.pumpAndSettle();
        expect(backend.paginations, 6);
        expect(earlier, findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await close(tester);
      }
    },
    variant: macOS,
  );

  testWidgets(
    'a failed initial prefetch exposes its error and a working history retry',
    (tester) async {
      final backend = HistoryBackend(initialCount: 3)
        ..paginationError = const ChatFailure('Offline. Try again.');
      try {
        await show(tester, backend);
        await tester.pump();
        await tester.pump();
        expect(rows, findsWidgets);
        expect(find.text('Offline. Try again.'), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 250));
        expect(earlier, findsOneWidget);
        backend.paginationError = null;
        await tester.tap(earlier);
        await tester.pumpAndSettle();
        expect(backend.paginations, 2);
        expect(controller.timeline.value.error, isNull);
        expect(controller.timeline.value.messages.length, greaterThan(3));
        expect(tester.takeException(), isNull);
      } finally {
        await close(tester);
      }
    },
    variant: macOS,
  );

  group('automatic history', () {
    Future<void> settle([bool Function()? done]) async {
      for (var turn = 0; turn < 400 && done?.call() != true; turn++) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    test('returning to a room refills the history the reader had', () async {
      final backend = HistoryBackend(initialCount: 120);
      final chat = ChatController(backend)..start();
      addTearDown(chat.dispose);
      await chat.selectRoom(firstRoom);
      await settle(() => chat.timeline.value.messages.length == 120);
      expect(chat.timeline.value.messages, hasLength(120));
      await chat.selectRoom(secondRoom);
      await settle(() => chat.timeline.value.room?.id == secondRoom.id);
      await settle();
      final before = backend.paginations;
      // A room nobody has open reopens with only its latest events.
      await chat.selectRoom(firstRoom);
      await settle(() => chat.timeline.value.messages.length >= 120);
      await settle();
      expect(chat.timeline.value.messages.length, greaterThanOrEqualTo(120));
      expect(backend.paginations - before, 2);
    });

    test('a room that opens empty pages back to its first message', () async {
      final backend = HistoryBackend(initialCount: 0);
      final chat = ChatController(backend)..start();
      addTearDown(chat.dispose);
      await chat.selectRoom(firstRoom);
      await settle(() => chat.timeline.value.messages.isNotEmpty);
      await settle();
      expect(chat.timeline.value.messages, hasLength(50));
      expect(backend.paginations, 1);
    });

    test('pages of hidden events are paged past, within a bound', () async {
      final backend = HistoryBackend(initialCount: 0)..hiddenOnlyPages = true;
      final chat = ChatController(backend)..start();
      addTearDown(chat.dispose);
      await chat.selectRoom(firstRoom);
      await settle(() => backend.paginations >= 20);
      await settle();
      expect(backend.paginations, 20);
      expect(chat.timeline.value.messages, isEmpty);
      expect(chat.timeline.value.loadingEarlier, isFalse);
      expect(chat.timeline.value.canLoadEarlier, isTrue);
    });
  });
}
