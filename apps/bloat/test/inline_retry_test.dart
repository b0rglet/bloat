import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/timeline/conversation_view.dart';
import 'package:bloat/features/timeline/timeline_layout.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'message_actions_controller_test.dart' show ActionBackend;
import 'thread_panes_test.dart' show settleController;

void main() {
  for (final fail in [false, true]) {
    testWidgets(
      'inline retry coalesces clicks and releases its guard after ${fail ? 'failure' : 'success'}',
      (tester) async {
        final gate = Completer<void>();
        final backend = ActionBackend()
          ..gate = gate
          ..fail = fail;
        final controller = ChatController(backend)..start();
        final layout = TimelineLayout();
        addTearDown(() async {
          if (!gate.isCompleted) gate.complete();
          await tester.pumpWidget(const SizedBox.shrink());
          await settleController(tester, controller.dispose());
          layout.dispose();
        });
        await controller.selectRoom(firstRoom);
        final state = TimelineState(
          room: firstRoom,
          messages: [
            ChatMessage(
              id: 'opaque-row',
              transactionId: 'queued-transaction',
              senderId: backend.userId,
              senderName: 'You',
              body: 'Failed message',
              timestamp: DateTime(2026),
              status: SendStatus.failed,
              isOwn: true,
            ),
          ],
        );
        controller.timeline.value = state;
        await tester.pumpWidget(
          BloatApplication(
            home: ConversationView(
              controller: controller,
              state: state,
              layout: layout,
            ),
          ),
        );
        await tester.pumpAndSettle();
        final retry = find.text('Retry send');
        await tester.tap(retry);
        await tester.tap(retry);
        expect(backend.calls, [
          ('retry', firstRoom.id, 'queued-transaction', null),
        ]);
        expect(controller.messageRequests.value, {
          '${firstRoom.id}|queued-transaction',
        });
        // Context-menu Retry uses this same controller entrypoint.
        await controller.retryMessage(firstRoom.id, 'queued-transaction');
        expect(backend.calls, hasLength(1));

        gate.complete();
        await tester.pumpAndSettle();
        expect(controller.messageRequests.value, isEmpty);
        expect(tester.takeException(), isNull);
        expect(
          find.text('The queued change could not be saved.'),
          fail ? findsOneWidget : findsNothing,
        );

        backend.fail = false;
        await tester.tap(retry);
        await tester.pumpAndSettle();
        expect(backend.calls, hasLength(2));
        expect(controller.messageRequests.value, isEmpty);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
