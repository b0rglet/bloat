import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/conversation_tools_backend.dart';
import 'package:bloat/core/message_actions_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/time_command.dart';

import 'chat_controller_test.dart'
    show ControlledBackend, firstRoom, secondRoom;

ChatMessage actionMessage(
  String id, {
  bool own = true,
  String body = 'Original text',
}) => ChatMessage(
  id: id,
  eventId: '\$event-$id',
  senderId: own ? '@tester:test' : '@peer:test',
  senderName: own ? 'You' : 'Peer',
  body: body,
  timestamp: DateTime(2026),
  isOwn: own,
  canReply: true,
  canEdit: own,
  canRedact: own,
  canReact: true,
);

class ActionBackend extends ControlledBackend implements MessageActionsBackend {
  final calls = <(String, String, String, String?)>[];
  Completer<void>? gate;
  bool fail = false;
  Future<void> _action(
    String kind,
    String room,
    String id, [
    String? value,
  ]) async {
    calls.add((kind, room, id, value));
    await gate?.future;
    if (fail) throw const ChatFailure('The queued change could not be saved.');
  }

  @override
  Future<void> replyMessage(String room, String id, String body) =>
      _action('reply', room, id, body);
  @override
  Future<void> editMessage(String room, String id, String body) =>
      _action('edit', room, id, body);
  @override
  Future<void> toggleReaction(String room, String id, String key) =>
      _action('react', room, id, key);
  @override
  Future<void> redactMessage(String room, String id) =>
      _action('redact', room, id);
  @override
  Future<void> cancelMessage(String room, String id) =>
      _action('cancel', room, id);
  @override
  Future<void> fetchReplyDetails(String room, String id) =>
      _action('fetch-reply', room, id);
  @override
  Future<void> retryMessage(String room, String id) =>
      _action('retry', room, id);
}

/// Edits with slash commands available, which /time needs.
class _ToolsBackend extends ActionBackend implements ConversationToolsBackend {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late ActionBackend backend;
  late ChatController controller;
  setUp(() {
    backend = ActionBackend();
    controller = ChatController(backend)..start();
  });
  tearDown(() => controller.dispose());

  test(
    'editing and switching rooms preserve the ordinary draft and edit buffer',
    () async {
      controller.saveDraft(firstRoom.id, 'Unsent new message');
      controller.beginEdit(firstRoom.id, actionMessage('one'));
      expect(controller.composerTextFor(firstRoom.id), 'Original text');
      controller.saveComposerText(firstRoom.id, 'Edited text');
      await controller.selectRoom(secondRoom);
      controller.saveDraft(secondRoom.id, 'Other room draft');
      await controller.selectRoom(firstRoom);
      expect(controller.composerTextFor(firstRoom.id), 'Edited text');
      expect(controller.draftFor(firstRoom.id), 'Unsent new message');
      controller.cancelComposition(firstRoom.id);
      expect(controller.composerTextFor(firstRoom.id), 'Unsent new message');
      expect(controller.draftFor(secondRoom.id), 'Other room draft');
    },
  );

  test('a failed edit keeps changes; a successful edit restores the ordinary draft', () async {
    controller.saveDraft(firstRoom.id, 'Original draft');
    controller.beginEdit(firstRoom.id, actionMessage('one'));
    controller.saveComposerText(firstRoom.id, 'Changed text');
    backend.fail = true;
    await expectLater(
      controller.submitMessage(firstRoom.id, 'Changed text'),
      throwsA(isA<ChatFailure>()),
    );
    expect(controller.composerTextFor(firstRoom.id), 'Changed text');
    expect(controller.draftFor(firstRoom.id), 'Original draft');
    backend.fail = false;
    await controller.submitMessage(firstRoom.id, 'Changed text');
    expect(controller.compositionFor(firstRoom.id), isNull);
    expect(controller.composerTextFor(firstRoom.id), 'Original draft');
    expect(backend.calls.last, ('edit', firstRoom.id, 'one', 'Changed text'));
  });

  test(
    'typing while a reply is enqueued cannot be cleared by its acknowledgement',
    () async {
      controller.beginReply(firstRoom.id, actionMessage('one', own: false));
      controller.saveComposerText(firstRoom.id, 'Submitted reply');
      backend.gate = Completer<void>();
      final sending = controller.submitMessage(firstRoom.id, 'Submitted reply');
      controller.saveComposerText(firstRoom.id, 'New typing during enqueue');
      backend.gate!.complete();
      await sending;
      expect(
        controller.composerTextFor(firstRoom.id),
        'New typing during enqueue',
      );
      expect(
        controller.compositionFor(firstRoom.id)?.kind,
        CompositionKind.reply,
      );
      controller.cancelComposition(firstRoom.id);
      expect(controller.draftFor(firstRoom.id), 'New typing during enqueue');
    },
  );

  test('a newer reply target survives an older request even when text is identical', () async {
    controller.beginReply(firstRoom.id, actionMessage('one', own: false));
    controller.saveComposerText(firstRoom.id, 'Same body');
    backend.gate = Completer<void>();
    final sending = controller.submitMessage(firstRoom.id, 'Same body');
    controller.beginReply(firstRoom.id, actionMessage('two', own: false));
    backend.gate!.complete();
    await sending;
    expect(controller.compositionFor(firstRoom.id)?.target.id, 'two');
    expect(controller.composerTextFor(firstRoom.id), 'Same body');
  });

  test('an SDK edit echo refreshes the target without keeping completed edit mode open', () async {
    await controller.selectRoom(firstRoom);
    controller.saveDraft(firstRoom.id, 'Draft to restore');
    controller.beginEdit(firstRoom.id, actionMessage('one'));
    controller.saveComposerText(firstRoom.id, 'Changed text');
    backend.gate = Completer<void>();
    final sending = controller.submitMessage(firstRoom.id, 'Changed text');
    backend.timelines[controller.timelineGeneration]!.add(
      TimelineBatch(
        subscriptionId: controller.timelineGeneration,
        sequence: 1,
        messages: [
          actionMessage('one', body: 'Changed text').copyWith(edited: true),
        ],
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(
      controller.compositionFor(firstRoom.id)?.target.body,
      'Changed text',
    );
    backend.gate!.complete();
    await sending;
    expect(controller.compositionFor(firstRoom.id), isNull);
    expect(controller.composerTextFor(firstRoom.id), 'Draft to restore');
  });

  test(
    'duplicate requests are coalesced and failure releases the busy state',
    () async {
      final message = actionMessage('one', own: false);
      backend.gate = Completer<void>();
      final first = controller.toggleReaction(firstRoom.id, message, '👍');
      await controller.toggleReaction(firstRoom.id, message, '👍');
      expect(backend.calls.length, 1);
      expect(controller.messageRequests.value, isNotEmpty);
      backend.gate!.complete();
      await first;
      expect(controller.messageRequests.value, isEmpty);
      backend.fail = true;
      await expectLater(
        controller.toggleReaction(firstRoom.id, message, '👍'),
        throwsA(isA<ChatFailure>()),
      );
      expect(controller.messageRequests.value, isEmpty);
    },
  );

  test('emoji reactions the account adds become recent reactions', () async {
    final message = actionMessage('one', own: false).copyWith(
      reactions: const [
        MessageReaction(key: '🐢', count: 1, senders: ['You'], selected: true),
      ],
    );
    for (final key in ['🚀', '🙏', 'lol', 'mxc://test/emoji', '🚀', '🇨🇦']) {
      await controller.toggleReaction(firstRoom.id, message, key);
    }
    expect(controller.pickerRecents.reactions, ['🇨🇦', '🚀', '🙏']);
    // Removing a reaction, or one that fails, is not a recent choice.
    await controller.toggleReaction(firstRoom.id, message, '🐢');
    backend.fail = true;
    await expectLater(
      controller.toggleReaction(firstRoom.id, message, '🔥'),
      throwsA(isA<ChatFailure>()),
    );
    expect(controller.pickerRecents.reactions, ['🇨🇦', '🚀', '🙏']);
  });

  test('a redacted target keeps unsaved edit text available for copying or cancellation', () async {
    await controller.selectRoom(firstRoom);
    controller.saveDraft(firstRoom.id, 'Ordinary draft');
    controller.beginEdit(firstRoom.id, actionMessage('one'));
    controller.saveComposerText(firstRoom.id, 'Unsaved edit');
    backend.timelines[controller.timelineGeneration]!.add(
      TimelineBatch(
        subscriptionId: controller.timelineGeneration,
        sequence: 1,
        messages: [
          actionMessage('one').copyWith(
            body: 'Message removed',
            kind: MessageKind.redacted,
            canEdit: false,
            canReply: false,
          ),
        ],
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(controller.compositionFor(firstRoom.id)?.target.canEdit, isFalse);
    expect(controller.composerTextFor(firstRoom.id), 'Unsaved edit');
    controller.cancelComposition(firstRoom.id);
    expect(controller.composerTextFor(firstRoom.id), 'Ordinary draft');
  });

  test(
    '/time in an edit is refused unless the message starts with it',
    () async {
      final tools = _ToolsBackend();
      final edits = ChatController(tools)..start();
      addTearDown(edits.dispose);
      edits.beginEdit(firstRoom.id, actionMessage('one'));
      await expectLater(
        edits.submitMessage(firstRoom.id, '/time tomorrow 4pm'),
        throwsA(
          isA<ChatFailure>().having(
            (failure) => failure.message,
            'message',
            timeCommandInEdit,
          ),
        ),
      );
      expect(tools.calls, isEmpty);
      edits.cancelComposition(firstRoom.id);

      // Sent with //time, it is text, and editing keeps it as text.
      edits.beginEdit(
        firstRoom.id,
        actionMessage('two', body: '/time is a band'),
      );
      await edits.submitMessage(firstRoom.id, '/time is a great band');
      expect(tools.calls.last, (
        'edit',
        firstRoom.id,
        'two',
        '/time is a great band',
      ));
    },
  );

  test(
    'a room command typed in a reply is refused, not sent as the reply',
    () async {
      final tools = _ToolsBackend();
      final replies = ChatController(tools)..start();
      addTearDown(replies.dispose);
      replies.beginReply(firstRoom.id, actionMessage('one', own: false));
      for (final (body, reason) in [
        ('/invite @bob:example.org', '/invite does not run in a reply'),
        ('/join #secret:example.org', 'Cancel the reply to use it'),
        ('/shrug', 'Unknown command'),
      ]) {
        await expectLater(
          replies.submitMessage(firstRoom.id, body),
          throwsA(
            isA<ChatFailure>().having(
              (failure) => failure.message,
              'message',
              contains(reason),
            ),
          ),
          reason: body,
        );
      }
      expect(tools.calls, isEmpty);
      expect(replies.compositionFor(firstRoom.id), isNotNull);
      // /me and // text still go out as the reply.
      await replies.submitMessage(firstRoom.id, '//invite is a word');
      expect(tools.calls.last.$1, 'reply');
    },
  );

  test('slash commands that run in a reply are allowed', () {
    expect(slashCommandInReplyError('/me waves'), isNull);
    expect(slashCommandInReplyError('/slap Sam'), isNull);
    expect(slashCommandInReplyError('/time tomorrow 4pm'), isNull);
    expect(slashCommandInReplyError('//topic'), isNull);
    expect(slashCommandInReplyError('plain words'), isNull);
    expect(slashCommandInReplyError('/topic Rust'), contains('/topic'));
  });
}
