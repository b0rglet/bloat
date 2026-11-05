import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/timeline/conversation_view.dart';
import 'package:bloat/features/timeline/timeline_layout.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart';
import 'concurrent_threads_test.dart';
import 'thread_panes_test.dart' show settleController;

void main() {
  for (final initial in [147, 499]) {
    testWidgets(
      'loaded thread reveals survive mounting and a hidden pane ($initial)',
      (tester) async {
        final main = ChatController(PaneBackend())..start();
        await main.selectRoom(firstRoom);
        await main.openThread(firstRoom, r'$root');
        final pane = main.threadPanel.value!;
        final backend = pane.backend as PaneBackend;
        backend.timelines[pane.timelineGeneration]!.add(
          TimelineBatch(
            subscriptionId: pane.timelineGeneration,
            sequence: 0,
            messages: List.generate(
              500,
              (i) => ChatMessage(
                id: 'reply-$i',
                eventId: '\$reply-$i',
                threadRootId: r'$root',
                senderId: '@peer:test',
                senderName: 'Peer',
                body: 'Thread reply $i with punctuation and 🦀',
                timestamp: DateTime(2026),
              ),
            ),
          ),
        );
        await pane.navigateToEvent(firstRoom, '\$reply-$initial');
        final visible = ValueNotifier(true), layout = TimelineLayout();
        await tester.pumpWidget(
          BloatApplication(
            home: Center(
              child: SizedBox(
                width: 400,
                height: 550,
                child: ValueListenableBuilder(
                  valueListenable: visible,
                  builder: (context, show, _) => ConversationView(
                    controller: pane,
                    state: pane.timeline.value,
                    layout: layout,
                    visible: show,
                    showHeader: false,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        void expectVisible(String id) {
          final viewport = tester.getRect(
            find.byKey(const ValueKey('timeline-viewport')),
          );
          final target = tester.getRect(
            find.byKey(ValueKey('target-message-$id')),
          );
          expect(target.overlaps(viewport), isTrue);
          expect(target.top, lessThan(viewport.bottom - 20));
          expect(target.bottom, greaterThan(viewport.top + 20));
        }

        expectVisible('\$reply-$initial');
        visible.value = false;
        await tester.pump();
        await pane.navigateToEvent(firstRoom, r'$reply-447');
        await tester.pump();
        visible.value = true;
        await tester.pumpAndSettle();
        expectVisible(r'$reply-447');
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        await settleController(tester, main.dispose());
        visible.dispose();
        layout.dispose();
      },
    );
  }
}
