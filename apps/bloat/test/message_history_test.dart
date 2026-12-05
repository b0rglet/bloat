import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/message_history_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:bloat/features/timeline/message_actions.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'message_actions_controller_test.dart' show ActionBackend, actionMessage;
import 'support/generic_platform.dart';

class _HistoryBackend extends ActionBackend implements EditHistoryBackend {
  final requests = <(String, String)>[];
  Object? failure;
  @override
  Future<List<MessageVersion>> editHistory(
    String roomId,
    String eventId,
  ) async {
    requests.add((roomId, eventId));
    if (failure case final error?) throw error;
    return [
      MessageVersion(body: 'Frist', timestamp: DateTime(2026, 1, 1, 9)),
      MessageVersion(
        body: 'First',
        formattedBody: '<em>First</em>',
        timestamp: DateTime(2026, 1, 1, 9, 5),
      ),
      MessageVersion(body: 'First!', timestamp: DateTime(2026, 1, 1, 9, 7)),
    ];
  }
}

void main() {
  useGenericPlatform();
  late ChatController controller;

  Future<void> show(
    WidgetTester tester,
    ChatMessage message, {
    ActionBackend? backend,
  }) async {
    final current = controller = ChatController(backend ?? _HistoryBackend())
      ..start();
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: BloatSelectionArea(
            child: UnconstrainedBox(
              constrainedAxis: Axis.horizontal,
              alignment: Alignment.topLeft,
              child: MessageActions(
                controller: controller,
                roomId: firstRoom.id,
                message: message,
                child: MessageRow(
                  message: message,
                  usernameColumnWidth: 120,
                  controller: controller,
                  roomId: firstRoom.id,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(current.dispose);
    });
  }

  Future<void> openMenu(WidgetTester tester, String id) async {
    await tester.tap(
      find.byKey(ValueKey('message-body-$id')),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
  }

  void expectVersions() {
    expect(find.text('Edit history'), findsOneWidget);
    expect(find.textContaining('Original · '), findsOneWidget);
    expect(find.textContaining('Edit 1 · '), findsOneWidget);
    expect(find.textContaining('Current · '), findsOneWidget);
    for (final body in ['Frist', 'First', 'First!']) {
      expect(find.text(body, findRichText: true), findsOneWidget);
    }
  }

  genericTestWidgets(
    'the menu and the edited marker list every version, the original first',
    (tester) async {
      final backend = _HistoryBackend();
      await show(
        tester,
        actionMessage('one', own: false, body: 'First!').copyWith(edited: true),
        backend: backend,
      );
      await openMenu(tester, 'one');
      await tester.tap(find.text('Edit history…'));
      await tester.pumpAndSettle();
      expectVersions();
      expect(backend.requests, [(firstRoom.id, r'$event-one')]);
      // Reads stay paused behind the dialog.
      expect(controller.conversationObscured.value, isTrue);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.text('Edit history'), findsNothing);
      expect(controller.conversationObscured.value, isFalse);

      await tester.tapOnText(find.textRange.ofSubstring('(edited)'));
      await tester.pumpAndSettle();
      expectVersions();
      expect(backend.requests, hasLength(2));
    },
  );

  genericTestWidgets(
    'only edited messages, with a backend that keeps history, offer it',
    (tester) async {
      await show(tester, actionMessage('plain'));
      await openMenu(tester, 'plain');
      expect(find.text('Copy text'), findsOneWidget);
      expect(find.text('Copy with spoilers'), findsNothing);
      expect(find.text('Edit history…'), findsNothing);
    },
  );

  genericTestWidgets(
    'Copy text keeps spoilers hidden; another item copies them',
    (tester) async {
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await show(
        tester,
        ChatMessage(
          id: 'spoiler',
          eventId: r'$event-spoiler',
          senderId: '@peer:test',
          senderName: 'Peer',
          body: 'Plot: The killer is Bob',
          formattedBody: 'Plot: <span data-mx-spoiler>The killer is Bob</span>',
          timestamp: DateTime(2026),
          isOwn: false,
          canReply: true,
          canEdit: false,
          canRedact: false,
          canReact: true,
        ),
        backend: ActionBackend(),
      );
      await openMenu(tester, 'spoiler');
      await tester.tap(find.text('Copy text'));
      await tester.pumpAndSettle();
      expect(copied, 'Plot: [Spoiler]');
      await openMenu(tester, 'spoiler');
      await tester.tap(find.text('Copy with spoilers'));
      await tester.pumpAndSettle();
      expect(copied, 'Plot: The killer is Bob');
    },
  );

  genericTestWidgets('without history support an edit offers none', (
    tester,
  ) async {
    await show(
      tester,
      actionMessage('edited').copyWith(edited: true),
      backend: ActionBackend(),
    );
    await openMenu(tester, 'edited');
    expect(find.text('Copy text'), findsOneWidget);
    expect(find.text('Edit history…'), findsNothing);
  });

  genericTestWidgets('a failed load explains itself and can be retried', (
    tester,
  ) async {
    final backend = _HistoryBackend()
      ..failure = const ChatFailure('You are offline.');
    await show(
      tester,
      actionMessage('one').copyWith(edited: true),
      backend: backend,
    );
    await openMenu(tester, 'one');
    await tester.tap(find.text('Edit history…'));
    await tester.pumpAndSettle();
    expect(find.text('You are offline.'), findsOneWidget);
    backend.failure = null;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expectVersions();
  });

  ChatMessage removed({String? deletedBody, String? deletedFormattedBody}) =>
      ChatMessage(
        id: 'gone',
        eventId: r'$gone',
        senderId: '@peer:test',
        senderName: 'Peer',
        body: 'Message removed',
        timestamp: DateTime(2026),
        kind: MessageKind.redacted,
        deletedBody: deletedBody,
        deletedFormattedBody: deletedFormattedBody,
      );

  genericTestWidgets('a deleted message shows what it said only when kept', (
    tester,
  ) async {
    await show(tester, removed());
    expect(find.text('Message removed', findRichText: true), findsOneWidget);
    expect(find.textContaining('Deleted: ', findRichText: true), findsNothing);

    await show(
      tester,
      removed(
        deletedBody: 'Secret words',
        deletedFormattedBody: '<strong>Secret</strong> words',
      ),
    );
    expect(
      find.text('Deleted: Secret words', findRichText: true),
      findsOneWidget,
    );
    expect(find.textContaining('Message removed'), findsNothing);
    // A deleted message offers no history, even if it had been edited.
    expect(find.textContaining('(edited)', findRichText: true), findsNothing);
  });
}
