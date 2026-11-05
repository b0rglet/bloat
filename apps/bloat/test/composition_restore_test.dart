import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/core/message_actions_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'message_actions_controller_test.dart' show ActionBackend, actionMessage;

class PersistentActions extends ActionBackend implements WorkspaceBackend {
  PersistentActions([this.initialWorkspace = const WorkspaceSnapshot()]);
  @override
  final WorkspaceSnapshot initialWorkspace;
  WorkspaceSnapshot? saved;
  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async {
    saved = value;
  }
}

void main() {
  test(
    'restored edits wait for SDK validation and use the refreshed row identity',
    () async {
      final firstBackend = PersistentActions();
      final first = ChatController(firstBackend)..start();
      first.saveDraft(firstRoom.id, 'Keep ordinary text');
      first.beginEdit(firstRoom.id, actionMessage('target'));
      first.saveComposerText(firstRoom.id, 'Recovered edit');
      await first.dispose();
      final backend = PersistentActions(
        WorkspaceSnapshot.fromJson(firstBackend.saved!.toJson()),
      );
      final second = ChatController(backend)..start();
      await second.selectRoom(firstRoom);
      expect(second.compositionFor(firstRoom.id)!.targetLoaded, isFalse);
      await expectLater(
        second.submitMessage(firstRoom.id, 'Recovered edit'),
        throwsA(isA<ChatFailure>()),
      );
      expect(backend.calls, isEmpty);
      backend.timelines[second.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: second.timelineGeneration,
          sequence: 0,
          messages: [
            ChatMessage(
              id: 'new-sdk-row',
              eventId: r'$event-target',
              senderId: '@tester:test',
              senderName: 'You',
              body: 'Original text',
              timestamp: DateTime(2026),
              isOwn: true,
              canEdit: true,
              canReply: true,
            ),
          ],
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(second.compositionFor(firstRoom.id)!.targetLoaded, isTrue);
      expect(second.composerTextFor(firstRoom.id), 'Recovered edit');
      await second.submitMessage(firstRoom.id, 'Recovered edit');
      expect(backend.calls.single, (
        'edit',
        firstRoom.id,
        'new-sdk-row',
        'Recovered edit',
      ));
      expect(second.draftFor(firstRoom.id), 'Keep ordinary text');
      expect(backend.saved!.compositions, isEmpty);
      await second.dispose();
    },
  );

  for (final edit in [false, true]) {
    test(
      '${edit ? 'edit' : 'reply'} text and target survive restart beside the ordinary draft',
      () async {
        final backend = PersistentActions();
        final first = ChatController(backend)..start();
        first.saveDraft(firstRoom.id, 'Ordinary text');
        if (edit) {
          first.beginEdit(firstRoom.id, actionMessage('target'));
        } else {
          first.beginReply(firstRoom.id, actionMessage('target', own: false));
        }
        first.saveComposerText(firstRoom.id, 'Unfinished composition');
        await first.dispose();
        final restored = WorkspaceSnapshot.fromJson(backend.saved!.toJson());
        final second = ChatController(PersistentActions(restored))..start();
        expect(
          second.compositionFor(firstRoom.id)?.kind,
          edit ? CompositionKind.edit : CompositionKind.reply,
        );
        expect(
          second.compositionFor(firstRoom.id)?.target.eventId,
          r'$event-target',
        );
        expect(second.composerTextFor(firstRoom.id), 'Unfinished composition');
        if (edit) expect(second.draftFor(firstRoom.id), 'Ordinary text');
        await second.dispose();
      },
    );
  }
}
