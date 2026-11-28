import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/features/composer/message_composer.dart';
import 'package:bloat/features/timeline/message_actions.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'composition_restore_test.dart' show PersistentActions;
import 'message_actions_controller_test.dart' show actionMessage;
import 'message_identity_test.dart' show ActionPane;
import 'support/generic_platform.dart';

void main() {
  useGenericPlatform();
  for (final thread in [false, true]) {
    for (final change in ['reply', 'cancel reply', 'edit', 'retype']) {
      test(
        '${thread ? 'thread' : 'room'} plain acknowledgement preserves $change intent',
        () async {
          final backend = ActionPane()..sendGate = Completer<void>();
          final owner = ChatController(backend);
          addTearDown(owner.dispose);
          final key = conversationKey(firstRoom.id, thread ? r'$root' : null);
          owner.saveComposerText(key, 'Thanks');
          final sending = owner.submitMessage(
            firstRoom.id,
            'Thanks',
            draftKey: key,
            threadRootId: thread ? r'$root' : null,
          );
          if (change == 'reply' || change == 'cancel reply') {
            owner.beginReply(key, actionMessage('next', own: false));
            if (change == 'cancel reply') owner.cancelComposition(key);
          } else if (change == 'edit') {
            owner.beginEdit(key, actionMessage('next'));
            owner.saveComposerText(key, 'Edited text');
          } else {
            owner.saveComposerText(key, 'Thanks again');
            owner.saveComposerText(key, 'Thanks');
          }
          final composition = owner.compositionFor(key);
          backend.sendGate!.complete();
          await sending;
          expect(owner.draftFor(key), 'Thanks');
          expect(owner.compositionFor(key), same(composition));
          expect(
            owner.composerTextFor(key),
            change == 'edit' ? 'Edited text' : 'Thanks',
          );
          await owner.flushLocalStateChecked();
          expect(backend.saved!.drafts[key], 'Thanks');
          expect(owner.pendingSubmissions.value, isEmpty);
        },
      );
    }
  }

  test(
    'unchanged draft and other-room work still allow acknowledgement',
    () async {
      final backend = PersistentActions()..sendGate = Completer<void>();
      final owner = ChatController(backend);
      addTearDown(owner.dispose);
      owner.saveComposerText(firstRoom.id, 'Thanks');
      final sending = owner.sendText(firstRoom.id, 'Thanks');
      owner.saveComposerText(firstRoom.id, 'Thanks');
      owner.beginReply(secondRoom.id, actionMessage('elsewhere', own: false));
      owner.saveComposerText(secondRoom.id, 'Other reply');
      backend.sendGate!.complete();
      await sending;
      expect(owner.draftFor(firstRoom.id), isEmpty);
      expect(backend.saved!.drafts[firstRoom.id], isNull);
      expect(owner.composerTextFor(secondRoom.id), 'Other reply');
    },
  );

  test(
    'direct send without a draft cannot clear newly typed equal text',
    () async {
      final backend = PersistentActions()..sendGate = Completer<void>();
      final owner = ChatController(backend);
      addTearDown(owner.dispose);
      final sending = owner.sendText(firstRoom.id, 'Thanks');
      owner.saveComposerText(firstRoom.id, 'Thanks');
      backend.sendGate!.complete();
      await sending;
      expect(owner.draftFor(firstRoom.id), 'Thanks');
      await owner.flushLocalStateChecked();
      expect(backend.saved!.drafts[firstRoom.id], 'Thanks');
    },
  );

  genericTestWidgets(
    'context-menu reply retains its body after plain intake succeeds',
    (tester) async {
      final backend = PersistentActions()..sendGate = Completer<void>();
      final owner = ChatController(backend);
      addTearDown(() async {
        if (!backend.sendGate!.isCompleted) backend.sendGate!.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(owner.dispose);
      });
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: Column(
              children: [
                Expanded(
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: MessageActions(
                      controller: owner,
                      roomId: firstRoom.id,
                      message: actionMessage('peer', own: false),
                      child: const SizedBox(
                        width: 400,
                        height: 40,
                        child: Text(
                          'Reply target',
                          key: ValueKey('reply-target'),
                        ),
                      ),
                    ),
                  ),
                ),
                MessageComposer(controller: owner, room: firstRoom),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('message-input'));
      await tester.enterText(input, 'Thanks');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('send-message')));
      await tester.pump();
      await tester.tap(
        find.byKey(const ValueKey('reply-target')),
        buttons: kSecondaryMouseButton,
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Reply'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Replying to Peer'), findsOneWidget);
      backend.sendGate!.complete();
      await tester.pumpAndSettle();
      expect(find.text('Replying to Peer'), findsOneWidget);
      expect(tester.widget<BloatTextField>(input).controller!.text, 'Thanks');
      expect(owner.composerTextFor(firstRoom.id), 'Thanks');
    },
  );
}
