import 'package:bloat/app/appearance_panel.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_model_adapters.dart';
import 'package:bloat/features/timeline/conversation_view.dart';
import 'package:bloat/features/timeline/timeline_layout.dart';
import 'package:bloat_matrix/bloat_matrix.dart' as matrix;
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart'
    show ControlledBackend, firstRoom, secondRoom;

void main() {
  testWidgets(
    'Appearance toggles joins and leaves off and on',
    (tester) async {
      var prefs = const AppearancePreferences();
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: SingleChildScrollView(
              child: AppearanceContent(
                preferences: prefs,
                onChanged: (value) => prefs = value,
              ),
            ),
          ),
        ),
      );
      final toggle = find.text('Show joins and leaves');
      await tester.ensureVisible(toggle);
      expect(prefs.showJoinsAndLeaves, isFalse);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(prefs.showJoinsAndLeaves, isTrue);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(prefs.showJoinsAndLeaves, isFalse);
    },
    variant: TargetPlatformVariant({TargetPlatform.macOS, TargetPlatform.iOS}),
  );

  testWidgets('joins and leaves toggle in place without becoming messages', (
    tester,
  ) async {
    final backend = ControlledBackend();
    final controller = ChatController(backend)..start();
    final layout = TimelineLayout();
    final show = ValueNotifier(false);
    await controller.selectRoom(firstRoom);
    final generation = controller.timelineGeneration;
    void publish(int sequence) {
      backend.timelines[generation]!.add(
        toTimelineBatch(
          matrix.TimelineUpdate(
            subscriptionId: generation,
            sequence: sequence,
            messages: [
              for (var i = 0; i < 60; i++)
                matrix.TimelineMessage(
                  id: 'row-$i',
                  eventId: 'event-$i',
                  senderId: '@sam:test',
                  senderName: 'Sam',
                  body: 'Message $i',
                  timestampMs: 1700000000000,
                  isOwn: false,
                  status: matrix.MessageStatus.sent,
                  kind: matrix.MessageKind.text,
                ),
            ],
            membershipChanges: [
              const matrix.TimelineMembership(
                messageIndex: 59,
                id: 'join',
                userId: '@alex:test',
                name: 'Alex',
                timestampMs: 1700000000000,
                joined: true,
              ),
              if (sequence > 0)
                const matrix.TimelineMembership(
                  messageIndex: 60,
                  id: 'leave',
                  userId: '@alex:test',
                  name: 'Alex',
                  timestampMs: 1700000000000,
                  joined: false,
                ),
            ],
          ),
          userId: backend.userId,
        ),
      );
    }

    publish(0);
    await tester.pumpWidget(
      ValueListenableBuilder(
        valueListenable: show,
        builder: (context, enabled, _) => BloatApplication(
          theme: bloatTheme(
            Brightness.dark,
            preferences: AppearancePreferences(showJoinsAndLeaves: enabled),
          ),
          home: CupertinoPageScaffold(
            child: ValueListenableBuilder(
              valueListenable: controller.timeline,
              builder: (context, state, _) => ConversationView(
                controller: controller,
                state: state,
                layout: layout,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Finder body(String id) => find.byKey(ValueKey('message-body-$id'));
    expect(body('join'), findsNothing);
    show.value = true;
    await tester.pumpAndSettle();
    expect(body('join'), findsOneWidget);
    expect(body('leave'), findsNothing);
    publish(1);
    await tester.pumpAndSettle();
    double top(String id) => tester.getTopLeft(body(id)).dy;
    expect(top('row-58'), lessThan(top('join')));
    expect(top('join'), lessThan(top('row-59')));
    expect(top('row-59'), lessThan(top('leave')));
    final notices = controller.timeline.value.messagesWithMembership!.where(
      (m) => m.kind == MessageKind.membership,
    );
    expect(notices.map((m) => m.body), ['joined the room', 'left the room']);
    expect(
      notices.every((m) => m.senderName == 'Alex' && m.eventId == null),
      isTrue,
    );
    expect(controller.timeline.value.messages, hasLength(60));
    expect(controller.visibility.value.messages.last.eventId, 'event-59');

    final scroll = tester.state<ScrollableState>(
      find
          .descendant(
            of: find.byKey(const ValueKey('timeline-viewport')),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    scroll.position.jumpTo(180);
    await tester.pumpAndSettle();
    final anchor = controller.workspace.scrollAnchors[firstRoom.id]!;
    final before = top(anchor.messageId);
    show.value = false;
    await tester.pumpAndSettle();
    expect(top(anchor.messageId), closeTo(before, 1));
    expect(body('join'), findsNothing);
    expect(body('leave'), findsNothing);
    expect(backend.openedRooms, [firstRoom.id]);
    await controller.selectRoom(secondRoom);
    expect(controller.cachedMessages(firstRoom.id, null), hasLength(60));
    expect(
      controller.cachedMessages(firstRoom.id, null, showJoinsAndLeaves: true),
      hasLength(62),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(controller.dispose);
    layout.dispose();
    show.dispose();
  });
}
