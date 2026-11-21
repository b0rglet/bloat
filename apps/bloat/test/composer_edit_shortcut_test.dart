import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/event_navigation_backend.dart';
import 'package:bloat/core/message_actions_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/features/composer/message_composer.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'message_actions_controller_test.dart' show ActionBackend;

class _Lookup extends ActionBackend
    implements LatestEditBackend, EventNavigationBackend {
  final opened = <String>[];

  @override
  Stream<TimelineBatch> watchEvent(
    String roomId,
    int subscriptionId,
    String eventId,
  ) {
    opened.add(eventId);
    return Stream.value(
      TimelineBatch(
        subscriptionId: subscriptionId,
        sequence: 0,
        messages: [_message(eventId)],
      ),
    );
  }

  @override
  Future<bool> loadNewer(int subscriptionId) async => true;

  @override
  Future<MessageLocation> resolveMessageLink(String link) =>
      throw UnimplementedError();

  final lookup = Completer<({String? eventId, String? next})>();
  int lookups = 0;

  @override
  Future<({String? eventId, String? next})> latestEditPage(
    String room, {
    String? threadRoot,
    String? from,
  }) {
    lookups++;
    return lookup.future;
  }
}

ChatMessage _message(
  String id, {
  String? root,
  bool mine = true,
  bool editable = true,
}) => ChatMessage(
  id: id,
  eventId: id,
  senderId: mine ? '@me:test' : '@peer:test',
  senderName: 'User',
  body: 'Text of $id',
  isOwn: mine,
  canEdit: editable,
  timestamp: DateTime(2026),
  threadRootId: root,
);

void main() {
  const root = r'$root';
  for (final thread in [false, true]) {
    testWidgets(
      'Up edits only my latest editable ${thread ? 'thread reply' : 'room message'}',
      (tester) async {
        final backend = ActionBackend();
        final controller = ChatController(backend);
        final key = conversationKey(firstRoom.id, thread ? root : null);
        final messages = [
          _message(r'$earlier'),
          _message(r'$room'),
          _message(root),
          _message(r'$thread', root: root),
          _message(r'$other', root: r'$otherRoot'),
          _message(r'$peer', root: thread ? root : null, mine: false),
          _message(r'$media', root: thread ? root : null, editable: false),
        ];
        controller.timeline.value = TimelineState(
          room: firstRoom,
          threadRootId: thread ? root : null,
          messages: messages,
        );
        addTearDown(controller.dispose);
        await tester.pumpWidget(
          BloatApplication(
            home: MessageComposer(
              controller: controller,
              room: firstRoom,
              draftKey: key,
              threadRootId: thread ? root : null,
            ),
          ),
        );
        final field = find.byKey(const ValueKey('message-input'));
        await tester.enterText(field, ' ');
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        expect(controller.compositionFor(key), isNull);
        await tester.enterText(field, '');
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        expect(controller.compositionFor(key), isNull);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pump();
        final wanted = thread ? r'$thread' : root;
        expect(controller.compositionFor(key)?.target.id, wanted);
        expect(
          tester.widget<BloatTextField>(field).controller!.text,
          'Text of $wanted',
        );
        await tester.enterText(field, 'Fixed');
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(backend.calls, [('edit', firstRoom.id, wanted, 'Fixed')]);
        expect(controller.compositionFor(key), isNull);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets(
    'Up from a search result opens the latest own event and binds its editable row',
    (tester) async {
      final backend = _Lookup(), controller = ChatController(backend)..start();
      addTearDown(controller.dispose);
      await controller.selectRoom(firstRoom);
      controller.timeline.value = TimelineState(
        room: firstRoom,
        focusEventId: r'$old',
        messages: [_message(r'$old')],
      );
      await tester.pumpWidget(
        BloatApplication(
          home: MessageComposer(controller: controller, room: firstRoom),
        ),
      );
      final field = find.byKey(const ValueKey('message-input'));
      await tester.tap(field);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      backend.lookup.complete((eventId: r'$newer', next: null));
      await tester.pumpAndSettle();
      expect(backend.opened, [r'$newer']);
      expect(controller.compositionFor(firstRoom.id)?.target.id, r'$newer');
      expect(
        tester.widget<BloatTextField>(field).controller!.text,
        r'Text of $newer',
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('looking up an older message cannot replace a new draft', (
    tester,
  ) async {
    final backend = _Lookup(), controller = ChatController(backend);
    addTearDown(controller.dispose);
    controller.timeline.value = TimelineState(
      room: firstRoom,
      focusEventId: r'$old',
      messages: [_message(r'$old')],
    );
    await tester.pumpWidget(
      BloatApplication(
        home: MessageComposer(controller: controller, room: firstRoom),
      ),
    );
    final field = find.byKey(const ValueKey('message-input'));
    await tester.tap(field);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    expect(backend.lookups, 1);
    await tester.enterText(field, 'New draft');
    backend.lookup.complete((eventId: r'$old', next: null));
    await tester.pump();
    expect(controller.compositionFor(firstRoom.id), isNull);
    expect(controller.draftFor(firstRoom.id), 'New draft');
    await tester.pumpWidget(const SizedBox());
  });
}
