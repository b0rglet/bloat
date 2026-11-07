import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'message_identity_test.dart' show ActionPane, publish, row;

void main() {
  for (final edit in [false, true]) {
    test(
      'thread ${edit ? 'edit' : 'reply'} survives pane disposal beside a writable main composer',
      () async {
        final backend = ActionPane();
        final main = ChatController(backend)..start();
        addTearDown(main.dispose);
        await main.selectRoom(firstRoom);
        final root = row('main:root', r'$root');
        publish(backend, main, [root]);
        expect(main.saveDraft(firstRoom.id, 'Main ordinary draft'), isTrue);
        expect(main.saveDraft(firstRoom.id, 'Main ordinary draft'), isTrue);
        await main.openThread(firstRoom, r'$root');
        final pane = main.threadPanel.value!;
        final firstView = backend.views.single as ActionPane;
        final key = conversationKey(firstRoom.id, r'$root');
        final target = row('old:reply', r'$target', root: r'$root');
        publish(firstView, pane, [target]);
        expect(pane.saveDraft(key, 'Ordinary thread draft'), isTrue);
        if (edit) {
          pane.beginEdit(key, target);
        } else {
          pane.beginReply(key, target);
        }
        expect(pane.saveComposerText(key, 'Unfinished composition'), isTrue);
        expect(pane.saveComposerText(key, 'Unfinished composition'), isTrue);
        final intent = pane.compositionFor(key)!.intent;

        await main.closeThread();
        expect(firstView.shutdowns, 1);
        expect(main.compositionFor(key)!.intent, same(intent));
        main.beginReply(firstRoom.id, root);
        main.cancelComposition(firstRoom.id);
        expect(
          main.saveDraft(firstRoom.id, 'Main draft after pane close'),
          isTrue,
        );
        await main.flushLocalStateChecked();
        expect(
          backend.saved!.drafts[firstRoom.id],
          'Main draft after pane close',
        );
        expect(backend.saved!.compositions.containsKey(key), isTrue);
        expect(backend.saved!.selectedRoomId, firstRoom.id);
        expect(firstView.saved, isNull);

        await main.openThread(firstRoom, r'$root');
        final reopened = main.threadPanel.value!;
        final secondView = backend.views.last as ActionPane;
        expect(reopened.compositionFor(key)!.intent, same(intent));
        expect(reopened.composerTextFor(key), 'Unfinished composition');
        expect(
          reopened.draftFor(key),
          edit ? 'Ordinary thread draft' : 'Unfinished composition',
        );
        publish(secondView, reopened, [
          row('new:reply', r'$target', root: r'$root'),
        ]);
        expect(reopened.compositionFor(key)!.target.id, 'new:reply');
        expect(reopened.compositionFor(key)!.intent, same(intent));
        await reopened.submitMessage(
          firstRoom.id,
          'Unfinished composition',
          draftKey: key,
          threadRootId: r'$root',
        );
        expect(secondView.calls, [(edit ? 'edit' : 'reply', 'new:reply')]);
        expect(firstView.calls, isEmpty);
        expect(backend.calls, isEmpty);
        expect(reopened.compositionFor(key), isNull);
        expect(backend.saved!.compositions.containsKey(key), isFalse);
        expect(
          backend.saved!.drafts[key],
          edit ? 'Ordinary thread draft' : isNull,
        );
        expect(
          backend.saved!.drafts[firstRoom.id],
          'Main draft after pane close',
        );
        expect(backend.saved!.selectedRoomId, firstRoom.id);
        expect(secondView.saved, isNull);
      },
    );
  }
}
