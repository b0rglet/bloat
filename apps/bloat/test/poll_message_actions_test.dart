import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/features/timeline/message_actions.dart';
import 'package:bloat/features/timeline/reaction_picker.dart';
import 'package:bloat/features/timeline/poll_card.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show ControlledBackend, firstRoom;
import 'message_actions_controller_test.dart' show ActionBackend, actionMessage;
import 'polls_test.dart' show PollTestBackend, pollMessage;
import 'support/generic_platform.dart';

class _ThreadOnlyBackend extends ControlledBackend implements ThreadBackend {
  final openedThreads = <String>[];

  @override
  Stream<TimelineBatch> watchThread(
    String room,
    int subscription,
    String root, {
    String? eventId,
  }) {
    openedThreads.add(root);
    return watchTimeline(room, subscription);
  }

  @override
  Future<void> sendThreadText(String room, String root, String body) async {}

  @override
  Future<void> markThreadRead(
    String room,
    String root,
    String event,
    bool public,
  ) async {}
}

ChatMessage ownPoll({bool closed = false}) =>
    actionMessage('poll-row', body: 'Lunch?').copyWith(
      kind: MessageKind.poll,
      poll: pollMessage(closed: closed).poll,
      canReply: false,
      canEdit: false,
      canReact: false,
    );

Future<ChatController> showMessage(
  WidgetTester tester,
  ControlledBackend backend,
  ChatMessage message, {
  bool inThread = false,
}) async {
  final controller = ChatController(backend)..start();
  if (inThread) {
    controller.timeline.value = const TimelineState(
      room: firstRoom,
      threadRootId: r'$thread-root',
    );
  }
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(controller.dispose);
  });
  await tester.pumpWidget(
    BloatApplication(
      theme: bloatTheme(Brightness.dark),
      home: CupertinoPageScaffold(
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 460,
            child: MessageActions(
              controller: controller,
              roomId: firstRoom.id,
              message: message,
              child: message.poll == null
                  ? Text(message.body)
                  : PollCard(
                      controller: controller,
                      roomId: firstRoom.id,
                      message: message,
                    ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return controller;
}

Future<void> openMenu(WidgetTester tester, ChatController controller) async {
  expect(find.bySemanticsLabel('Message actions'), findsOneWidget);
  await tester.tap(find.text('Lunch?'), buttons: kSecondaryMouseButton);
  await tester.pumpAndSettle();
  expect(controller.conversationObscured.value, isTrue);
}

Future<void> dismissMenu(WidgetTester tester, ChatController controller) async {
  await tester.sendKeyEvent(LogicalKeyboardKey.escape);
  await tester.pumpAndSettle();
  expect(controller.conversationObscured.value, isFalse);
}

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'the emoji picker searches all categories and sends the selected sequence',
    (tester) async {
      final backend = ActionBackend();
      final message = actionMessage('target', body: 'Lunch?');
      final controller = await showMessage(tester, backend, message);
      final catalog = await tester.runAsync(
        () => loadReactionEmoji(rootBundle),
      );
      expect(catalog, hasLength(3972));
      Future<void> picker() async {
        await openMenu(tester, controller);
        await tester.tap(find.bySemanticsLabel('Choose emoji…'));
        await tester.pumpAndSettle();
      }

      await picker();
      expect(find.byKey(const ValueKey('😀')), findsOneWidget);
      await tester.tap(find.text('Smileys & Emotion'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Flags'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('🏁')), findsOneWidget);
      final field = find.byType(CupertinoTextField);
      await tester.enterText(field, 'woman astronaut medium-dark');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('👩🏾‍🚀')));
      await tester.pumpAndSettle();
      expect(backend.calls.last, (
        'react',
        firstRoom.id,
        message.id,
        '👩🏾‍🚀',
      ));
      await picker();
      await tester.enterText(field, 'ship it');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Use as text reaction'));
      await tester.pumpAndSettle();
      expect(backend.calls.last, (
        'react',
        firstRoom.id,
        message.id,
        'ship it',
      ));
      expect(controller.conversationObscured.value, isFalse);
    },
  );

  for (final closed in [false, true]) {
    genericTestWidgets(
      '${closed ? 'closed' : 'open'} sent own poll can be removed after confirmation',
      (tester) async {
        final backend = PollTestBackend();
        final message = ownPoll(closed: closed);
        final controller = await showMessage(tester, backend, message);
        expect(message.isOwn, isTrue);
        expect(message.status, SendStatus.sent);
        expect(message.canRedact, isTrue);
        await openMenu(tester, controller);
        expect(find.text('Copy text'), findsNothing);
        expect(find.text('Edit message'), findsNothing);
        await tester.tap(find.text('Remove message'));
        await tester.pumpAndSettle();
        expect(find.text('Remove your message?'), findsOneWidget);
        expect(controller.conversationObscured.value, isTrue);
        expect(backend.calls, isEmpty);
        await tester.tap(find.text('Keep message'));
        await tester.pumpAndSettle();
        expect(backend.calls, isEmpty);
        expect(controller.conversationObscured.value, isFalse);

        await openMenu(tester, controller);
        await tester.tap(find.text('Remove message'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Remove message'));
        await tester.pumpAndSettle();
        expect(backend.calls, [('redact', firstRoom.id, message.id, null)]);
        expect(backend.votes, isEmpty);
        expect(backend.closed, 0);
        expect(controller.conversationObscured.value, isFalse);
        expect(tester.takeException(), isNull);
      },
    );
  }

  genericTestWidgets(
    'an actionable poll retains its ordinary primary-click voting',
    (tester) async {
      final backend = PollTestBackend();
      final controller = await showMessage(tester, backend, ownPoll());
      expect(find.bySemanticsLabel('Message actions'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('poll-answer-pizza')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Vote'));
      await tester.pumpAndSettle();
      expect(backend.votes, [
        ['pizza'],
      ]);
      expect(backend.calls, isEmpty);
      expect(controller.conversationObscured.value, isFalse);
    },
  );

  for (final (name, message) in [
    ('Reply', ownPoll().copyWith(canRedact: false, canReply: true)),
    ('Edit message', ownPoll().copyWith(canRedact: false, canEdit: true)),
    ('Choose emoji…', ownPoll().copyWith(canRedact: false, canReact: true)),
  ]) {
    genericTestWidgets('a non-text message exposes its sole $name capability', (
      tester,
    ) async {
      final controller = await showMessage(tester, ActionBackend(), message);
      await openMenu(tester, controller);
      expect(find.bySemanticsLabel(name), findsOneWidget);
      expect(find.text('Remove message'), findsNothing);
      await dismissMenu(tester, controller);
    });
  }

  for (final readOnly in [false, true]) {
    genericTestWidgets(
      '${readOnly ? 'read-only' : 'actionless'} poll has no empty menu or action focus target',
      (tester) async {
        final controller = await showMessage(
          tester,
          readOnly ? ControlledBackend() : ActionBackend(),
          ownPoll().copyWith(canRedact: readOnly),
        );
        expect(find.bySemanticsLabel('Message actions'), findsNothing);
        await tester.tap(find.text('Lunch?'), buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        expect(find.text('Remove message'), findsNothing);
        expect(controller.conversationObscured.value, isFalse);
      },
    );
  }

  genericTestWidgets('read-only text retains Copy without mutation actions', (
    tester,
  ) async {
    final controller = await showMessage(
      tester,
      ControlledBackend(),
      actionMessage('text', body: 'Lunch?'),
    );
    await openMenu(tester, controller);
    expect(find.text('Copy text'), findsOneWidget);
    expect(find.text('Reply'), findsNothing);
    expect(find.text('Edit message'), findsNothing);
    expect(find.text('Remove message'), findsNothing);
    await dismissMenu(tester, controller);
  });

  genericTestWidgets('a non-text thread-only action opens its original event', (
    tester,
  ) async {
    final backend = _ThreadOnlyBackend();
    final message = ownPoll().copyWith(canRedact: false);
    final controller = await showMessage(tester, backend, message);
    expect(controller.canActOnMessages, isFalse);
    await openMenu(tester, controller);
    expect(find.text('Reply in thread'), findsOneWidget);
    expect(find.text('Remove message'), findsNothing);
    await tester.tap(find.text('Reply in thread'));
    await tester.pumpAndSettle();
    expect(backend.openedThreads, [message.eventId]);
    expect(controller.timeline.value.threadRootId, message.eventId);
    expect(controller.conversationObscured.value, isFalse);
  });

  genericTestWidgets('thread-only menus are absent inside an existing thread', (
    tester,
  ) async {
    final controller = await showMessage(
      tester,
      _ThreadOnlyBackend(),
      ownPoll().copyWith(canRedact: false),
      inThread: true,
    );
    expect(find.bySemanticsLabel('Message actions'), findsNothing);
    expect(controller.conversationObscured.value, isFalse);
  });

  genericTestWidgets(
    'a row without an event identity cannot expose an empty thread menu',
    (tester) async {
      await showMessage(
        tester,
        _ThreadOnlyBackend(),
        ChatMessage(
          id: 'unknown',
          senderId: '@peer:test',
          senderName: 'Peer',
          body: 'Lunch?',
          timestamp: DateTime(2026),
          kind: MessageKind.unsupported,
        ),
      );
      expect(find.bySemanticsLabel('Message actions'), findsNothing);
    },
  );

  for (final status in [SendStatus.pending, SendStatus.failed]) {
    genericTestWidgets(
      'pending non-text ${status.name} send keeps its queue controls',
      (tester) async {
        final backend = ActionBackend();
        final controller = await showMessage(
          tester,
          backend,
          ChatMessage(
            id: 'pending-poll',
            senderId: '@tester:test',
            senderName: 'You',
            body: 'Lunch?',
            timestamp: DateTime(2026),
            isOwn: true,
            kind: MessageKind.poll,
            poll: pollMessage().poll,
            transactionId: 'send-transaction',
            status: status,
          ),
        );
        await openMenu(tester, controller);
        expect(
          find.text('Retry send'),
          status == SendStatus.failed ? findsOneWidget : findsNothing,
        );
        await tester.tap(find.text('Cancel send'));
        await tester.pumpAndSettle();
        expect(backend.calls, [
          ('cancel', firstRoom.id, 'send-transaction', null),
        ]);
      },
    );
  }

  genericTestWidgets(
    'non-text pending changes remain actionable without row mutation capabilities',
    (tester) async {
      final backend = ActionBackend();
      final controller = await showMessage(
        tester,
        backend,
        ownPoll(closed: true).copyWith(
          canRedact: false,
          pendingChanges: const [
            PendingChange(
              transactionId: 'vote-transaction',
              kind: 'vote',
              failed: true,
              canRetry: true,
            ),
          ],
        ),
      );
      await openMenu(tester, controller);
      // The poll also has inline queue controls under the popup's barrier.
      final retry = find.text('Retry vote').hitTestable();
      expect(retry, findsOneWidget);
      expect(find.text('Cancel vote').hitTestable(), findsOneWidget);
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(backend.calls, [
        ('retry', firstRoom.id, 'vote-transaction', null),
      ]);
      expect(controller.conversationObscured.value, isFalse);
    },
  );
}
