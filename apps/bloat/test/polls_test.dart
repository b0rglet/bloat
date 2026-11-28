import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/poll_backend.dart';
import 'package:bloat/features/composer/message_composer.dart';
import 'package:bloat/features/timeline/poll_card.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'message_actions_controller_test.dart' show ActionBackend;
import 'support/generic_platform.dart';

class PollTestBackend extends ActionBackend implements PollBackend {
  final votes = <List<String>>[];
  int closed = 0;
  (String, List<String>, int, bool, String?)? created;
  @override
  Future<void> createPoll(
    String roomId,
    String question,
    List<String> answers, {
    int maxSelections = 1,
    bool hideResults = false,
    String? threadRootId,
  }) async {
    if (this.fail) throw const ChatFailure('Could not save the poll.');
    created = (question, answers, maxSelections, hideResults, threadRootId);
    await gate?.future;
  }

  @override
  Future<void> votePoll(
    String roomId,
    String messageId,
    List<String> answers,
  ) async {
    votes.add(answers);
    await gate?.future;
    if (this.fail) throw const ChatFailure('Could not save the vote.');
  }

  @override
  Future<void> endPoll(String roomId, String messageId) async {
    closed++;
  }
}

ChatMessage pollMessage({
  bool closed = false,
  bool hidden = false,
  bool selected = false,
  int max = 1,
  List<PendingChange> pending = const [],
}) => ChatMessage(
  id: 'poll-row',
  eventId: r'$poll',
  senderId: '@tester:test',
  senderName: 'Tester',
  body: 'Lunch?',
  timestamp: DateTime(2026),
  kind: MessageKind.poll,
  pendingChanges: pending,
  poll: ChatPoll(
    question: 'Lunch?',
    maxSelections: max,
    totalVoters: hidden ? 0 : 2,
    closed: closed,
    resultsVisible: !hidden,
    canVote: !closed,
    canEnd: !closed,
    answers: [
      PollAnswer(
        id: 'pizza',
        text: 'Pizza',
        votes: hidden ? 0 : 2,
        selected: selected,
      ),
      PollAnswer(id: 'soup', text: 'Soup', votes: 0, selected: false),
    ],
  ),
);

void main() {
  useGenericPlatform();
  late PollTestBackend backend;
  late ChatController controller;
  setUp(() {
    backend = PollTestBackend();
    controller = ChatController(backend)..start();
  });
  tearDown(() => controller.dispose());

  Future<void> showCard(WidgetTester tester, ChatMessage message) async {
    await tester.pumpWidget(
      BloatApplication(
        theme: bloatTheme(Brightness.dark),
        home: CupertinoPageScaffold(
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 320,
              child: PollCard(
                controller: controller,
                roomId: firstRoom.id,
                message: message,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  genericTestWidgets(
    'single choice replaces the draft; duplicate clicks cannot queue two votes',
    (tester) async {
      await showCard(tester, pollMessage());
      await tester.tap(find.byKey(const ValueKey('poll-answer-pizza')));
      await tester.tap(find.byKey(const ValueKey('poll-answer-soup')));
      await tester.pump();
      backend.gate = Completer<void>();
      await tester.tap(find.text('Vote'));
      await tester.pump();
      await tester.tap(find.text('Vote'));
      expect(backend.votes, [
        ['soup'],
      ]);
      backend.gate!.complete();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'polls fit the compact IRC columns and allow creators to close',
    (tester) async {
      final message = pollMessage().copyWith(
        reactions: const [MessageReaction(key: '👍', count: 1)],
      );
      await tester.pumpWidget(
        BloatApplication(
          theme: bloatTheme(Brightness.dark),
          home: CupertinoPageScaffold(
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 540,
                child: MessageRow(
                  message: message,
                  usernameColumnWidth: 110,
                  pollView: PollCard(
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
      expect(
        tester
            .getSize(find.byKey(const ValueKey('username-column-poll-row')))
            .width,
        110,
      );
      expect(find.text('Lunch?'), findsOneWidget);
      // A footer must not pull the username down to the bottom of the poll.
      expect(
        (tester.getTopLeft(find.text('Tester')).dy -
                tester.getTopLeft(find.text('Lunch?')).dy)
            .abs(),
        lessThan(12),
      );
      await tester.tap(find.text('Close poll'));
      await tester.pumpAndSettle();
      expect(backend.closed, 1);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'multiple selections and withdrawal use stable option IDs',
    (tester) async {
      await showCard(tester, pollMessage(max: 2));
      await tester.tap(find.byKey(const ValueKey('poll-answer-pizza')));
      await tester.tap(find.byKey(const ValueKey('poll-answer-soup')));
      await tester.pump();
      await tester.tap(find.text('Vote'));
      await tester.pumpAndSettle();
      expect(backend.votes.single.toSet(), {'pizza', 'soup'});
      await showCard(tester, pollMessage(max: 2, selected: true));
      await tester.tap(find.text('Withdraw vote'));
      await tester.pumpAndSettle();
      expect(backend.votes.last, isEmpty);
    },
  );

  genericTestWidgets(
    'hidden results stay hidden and closed polls expose no voting controls',
    (tester) async {
      await showCard(tester, pollMessage(hidden: true));
      expect(find.text('Results hidden until the poll closes'), findsOneWidget);
      expect(find.text('0 voters'), findsNothing);
      await showCard(tester, pollMessage(closed: true));
      expect(find.text('Poll closed'), findsOneWidget);
      expect(find.text('2 voters'), findsOneWidget);
      expect(find.text('Vote'), findsNothing);
      expect(find.text('Close poll'), findsNothing);
    },
  );

  genericTestWidgets('a failed queued vote can be retried or cancelled', (
    tester,
  ) async {
    await showCard(
      tester,
      pollMessage(
        pending: const [
          PendingChange(
            transactionId: 'vote-txn',
            kind: 'vote',
            failed: true,
            canRetry: true,
          ),
        ],
      ),
    );
    expect(find.text('Vote failed'), findsOneWidget);
    await tester.tap(find.text('Retry vote'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel vote'));
    await tester.pumpAndSettle();
    expect(backend.calls.map((c) => (c.$1, c.$3)), [
      ('retry', 'vote-txn'),
      ('cancel', 'vote-txn'),
    ]);
  });

  genericTestWidgets(
    'the poll command opens the thread editor and preserves other drafts across retries',
    (tester) async {
      controller.saveDraft(firstRoom.id, 'Keep this text');
      await tester.pumpWidget(
        BloatApplication(
          theme: bloatTheme(Brightness.dark),
          home: CupertinoPageScaffold(
            child: Align(
              alignment: Alignment.bottomCenter,
              child: MessageComposer(
                controller: controller,
                room: firstRoom,
                threadRootId: r'$root',
                draftKey: 'thread-draft',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byIcon(CupertinoIcons.chart_bar), findsNothing);
      final input = find.byKey(const ValueKey('message-input'));
      await tester.enterText(input, '/po');
      await tester.pump();
      await tester.tap(find.text('/poll'));
      expect(controller.draftFor('thread-draft'), isEmpty);
      await tester.pumpAndSettle();
      expect(controller.conversationObscured.value, isTrue);
      await tester.tap(find.text('Create poll'));
      await tester.pumpAndSettle();
      expect(backend.created, isNull);
      // The composer stays mounted under the dialog.
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('poll-question')),
          matching: find.byType(EditableText),
        ),
        ' Lunch? ',
      );
      await tester.enterText(
        find.descendant(
          of: find.byWidgetPredicate(
            (w) => w is BloatTextField && w.label == 'Answer 1',
          ),
          matching: find.byType(EditableText),
        ),
        ' Pizza ',
      );
      await tester.enterText(
        find.descendant(
          of: find.byWidgetPredicate(
            (w) => w is BloatTextField && w.label == 'Answer 2',
          ),
          matching: find.byType(EditableText),
        ),
        'Soup',
      );
      await tester.tap(find.text('Allow multiple answers'));
      await tester.tap(find.text('Hide results until the poll closes'));
      backend.fail = true;
      await tester.tap(find.text('Create poll'));
      await tester.pumpAndSettle();
      expect(find.text('Could not save the poll.'), findsOneWidget);
      expect(find.text(' Lunch? '), findsOneWidget);
      backend.fail = false;
      await tester.tap(find.text('Create poll'));
      await tester.pumpAndSettle();
      expect(backend.created!.$1, 'Lunch?');
      expect(backend.created!.$2, ['Pizza', 'Soup']);
      expect(
        (backend.created!.$3, backend.created!.$4, backend.created!.$5),
        (2, true, r'$root'),
      );
      expect(controller.draftFor(firstRoom.id), 'Keep this text');
      expect(controller.conversationObscured.value, isFalse);
      expect(tester.takeException(), isNull);
    },
  );
}
