import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/message_actions_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/workspace.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'composition_restore_test.dart' show PersistentActions;
import 'concurrent_threads_test.dart' show PaneBackend;

ChatMessage row(
  String id,
  String? event, {
  String body = 'Original',
  String? root,
  String? transaction,
}) => ChatMessage(
  id: id,
  eventId: event,
  transactionId: transaction,
  threadRootId: root,
  senderId: '@tester:test',
  senderName: 'You',
  body: body,
  timestamp: DateTime(2026),
  isOwn: true,
  canEdit: true,
  canReply: true,
  canRedact: true,
  canReact: true,
);

class ActionPane extends PaneBackend implements MessageActionsBackend {
  final calls = <(String, String)>[];
  @override
  Future<ChatBackend> createTimelineView() async {
    final view = ActionPane();
    views.add(view);
    return view;
  }

  @override
  Future<void> replyMessage(String room, String id, String body) async =>
      calls.add(('reply', id));
  @override
  Future<void> editMessage(String room, String id, String body) async =>
      calls.add(('edit', id));
  @override
  Future<void> toggleReaction(String room, String id, String key) async =>
      calls.add(('react', id));
  @override
  Future<void> redactMessage(String room, String id) async =>
      calls.add(('redact', id));
  @override
  Future<void> cancelMessage(String room, String id) async {}
  @override
  Future<void> fetchReplyDetails(String room, String id) async =>
      calls.add(('fetch', id));
}

void publish(
  PaneBackend backend,
  ChatController controller,
  List<ChatMessage> rows, {
  int sequence = 0,
}) {
  backend.timelines[controller.timelineGeneration]!.add(
    TimelineBatch(
      subscriptionId: controller.timelineGeneration,
      sequence: sequence,
      messages: rows,
    ),
  );
}

void main() {
  for (final edit in [true, false]) {
    test(
      'restored ${edit ? 'edit' : 'reply'} ignores a reused row ID',
      () async {
        final original = PersistentActions();
        final first = ChatController(original)..start();
        if (edit) {
          first.beginEdit(firstRoom.id, row('7', r'$intended'));
        } else {
          first.beginReply(firstRoom.id, row('7', r'$intended'));
        }
        first.saveComposerText(firstRoom.id, 'Recovered text');
        await first.dispose();
        final backend = PersistentActions(
          WorkspaceSnapshot.fromJson(original.saved!.toJson()),
        );
        final second = ChatController(backend)..start();
        addTearDown(second.dispose);
        await second.selectRoom(firstRoom);
        void batch(int sequence, List<ChatMessage> messages) =>
            backend.timelines[second.timelineGeneration]!.add(
              TimelineBatch(
                subscriptionId: second.timelineGeneration,
                sequence: sequence,
                messages: messages,
              ),
            );
        batch(0, [row('7', r'$unrelated')]);
        await Future<void>.delayed(Duration.zero);
        expect(second.compositionFor(firstRoom.id)!.targetLoaded, isFalse);
        await expectLater(
          second.submitMessage(firstRoom.id, 'Recovered text'),
          throwsA(isA<ChatFailure>()),
        );
        expect(backend.calls, isEmpty);
        batch(1, [row('7', r'$unrelated'), row('9', r'$intended')]);
        await Future<void>.delayed(Duration.zero);
        expect(
          second.compositionFor(firstRoom.id)!.target.eventId,
          r'$intended',
        );
        await second.submitMessage(firstRoom.id, 'Recovered text');
        expect(backend.calls.single, (
          edit ? 'edit' : 'reply',
          firstRoom.id,
          '9',
          'Recovered text',
        ));
      },
    );
  }

  test(
    'an already loaded edit rebinds when only its opaque row handle changes',
    () async {
      final backend = PersistentActions();
      final controller = ChatController(backend)..start();
      addTearDown(controller.dispose);
      await controller.selectRoom(firstRoom);
      controller.beginEdit(firstRoom.id, row('old:7', r'$intended'));
      backend.timelines[controller.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: controller.timelineGeneration,
          sequence: 0,
          messages: [row('new:7', r'$intended')],
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await controller.submitMessage(firstRoom.id, 'Changed');
      expect(backend.calls.single, ('edit', firstRoom.id, 'new:7', 'Changed'));
    },
  );

  test(
    'restored local edit follows transaction identity through acknowledgement',
    () async {
      final original = PersistentActions();
      final first = ChatController(original)..start();
      first.beginEdit(firstRoom.id, row('7', null, transaction: 'local-send'));
      first.saveComposerText(firstRoom.id, 'Recovered');
      await first.dispose();
      final backend = PersistentActions(
        WorkspaceSnapshot.fromJson(original.saved!.toJson()),
      );
      final controller = ChatController(backend)..start();
      addTearDown(controller.dispose);
      await controller.selectRoom(firstRoom);
      backend.timelines[controller.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: controller.timelineGeneration,
          sequence: 0,
          messages: [
            row('7', r'$unrelated'),
            row('9', r'$acknowledged', transaction: 'local-send'),
          ],
        ),
      );
      await Future<void>.delayed(Duration.zero);
      await controller.submitMessage(firstRoom.id, 'Recovered');
      expect(backend.calls.single, ('edit', firstRoom.id, '9', 'Recovered'));
    },
  );

  test(
    'an injected thread root routes actions through its owning main backend',
    () async {
      final backend = ActionPane();
      final main = ChatController(backend)..start();
      addTearDown(main.dispose);
      await main.selectRoom(firstRoom);
      publish(backend, main, [row('7', r'$root')]);
      await main.openThread(firstRoom, r'$root');
      final pane = main.threadPanel.value!;
      final side = backend.views.single as ActionPane;
      publish(
        side,
        pane,
        List.generate(500, (i) => row('${i + 1}', '\$reply$i', root: r'$root')),
      );
      final root = pane.timeline.value.messages.first;
      expect(root.eventId, r'$root');
      expect(pane.backendForMessage(root), same(backend));
      await pane.redactMessage(firstRoom.id, root);
      await pane.toggleReaction(firstRoom.id, root, '👍');
      await pane.fetchReplyDetails(firstRoom.id, root);
      pane.beginEdit(pane.timeline.value.draftKey, root);
      await pane.submitMessage(
        firstRoom.id,
        'Edited root',
        draftKey: pane.timeline.value.draftKey,
      );
      expect(backend.calls, [
        ('redact', '7'),
        ('react', '7'),
        ('fetch', '7'),
        ('edit', '7'),
      ]);
      expect(side.calls, isEmpty);
      pane.beginReply(pane.timeline.value.draftKey, root);
      await pane.submitMessage(
        firstRoom.id,
        'Quoted thread root',
        draftKey: pane.timeline.value.draftKey,
        threadRootId: r'$root',
      );
      expect(side.calls.single, ('reply', r'$root'));
      expect(backend.calls.length, 4);
    },
  );

  test(
    'refreshing a real side root preserves its side action handle',
    () async {
      final backend = ActionPane();
      final main = ChatController(backend)..start();
      addTearDown(main.dispose);
      await main.selectRoom(firstRoom);
      publish(backend, main, [row('7', r'$root')]);
      await main.openThread(firstRoom, r'$root');
      final pane = main.threadPanel.value!;
      final side = backend.views.single as ActionPane;
      publish(side, pane, [
        row('0', r'$root'),
        row('7', r'$reply', root: r'$root'),
      ]);
      publish(backend, main, [row('7', r'$root', body: 'Edited')], sequence: 1);
      final root = pane.timeline.value.messages.first;
      expect(root.body, 'Edited');
      expect(root.id, '0');
      expect(pane.backendForMessage(root), same(side));
      await pane.toggleReaction(firstRoom.id, root, '👍');
      expect(side.calls.single, ('react', '0'));
      expect(backend.calls, isEmpty);
    },
  );
}
