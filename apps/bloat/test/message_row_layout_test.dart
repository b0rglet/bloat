import 'package:bloat/core/models.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final scenario in ['plain', 'wrapped', 'reply', 'attachment']) {
    testWidgets(
      '$scenario row keeps its column geometry below the new-messages divider',
      (tester) async {
        ChatMessage message(String id, bool decorated) => ChatMessage(
          id: id,
          eventId: '\$$id',
          senderId: '@bob:test',
          senderName: 'Bob',
          body: scenario == 'wrapped'
              ? List.filled(6, 'A message that wraps naturally.').join(' ')
              : 'A compact message',
          timestamp: DateTime(2026, 10, 30, 12, 34),
          readers: decorated
              ? const [(userId: '@reader:test', timestamp: null)]
              : const [],
          reply: scenario == 'reply'
              ? const ReplyPreview(
                  eventId: r'$original',
                  senderId: '@alice:test',
                  senderName: 'Alice',
                  body: 'Quoted content above the message baseline',
                  unavailable: false,
                )
              : null,
        );
        for (final width in [90.0, 180.0]) {
          await tester.pumpWidget(
            BloatApplication(
              theme: bloatTheme(Brightness.dark),
              home: CupertinoPageScaffold(
                child: Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: 640,
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final decorated in [false, true])
                            MessageRow(
                              key: ValueKey(decorated ? 'decorated' : 'plain'),
                              message: message(
                                decorated ? 'second' : 'first',
                                decorated,
                              ),
                              usernameColumnWidth: width,
                              firstUnread: decorated,
                              attachmentView: scenario == 'attachment'
                                  ? const SizedBox(
                                      width: 180,
                                      height: 70,
                                      child: Text('Attachment preview'),
                                    )
                                  : null,
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final plain = find.byKey(const ValueKey('plain'));
          final decorated = find.byKey(const ValueKey('decorated'));
          final divider = tester.getRect(
            find.byKey(const ValueKey(r'first-unread-$second')),
          );
          final decoratedRect = tester.getRect(decorated);
          expect(divider.topLeft, decoratedRect.topLeft);
          final first = tester.getRect(plain),
              second = Rect.fromLTRB(
                decoratedRect.left,
                divider.bottom,
                decoratedRect.right,
                decoratedRect.bottom,
              );
          expect(first.size, second.size);
          for (final text in ['Bob', '2026-10-30 12:34:00']) {
            final a = tester.getRect(
              find.descendant(of: plain, matching: find.text(text)),
            );
            final b = tester.getRect(
              find.descendant(of: decorated, matching: find.text(text)),
            );
            expect(a.shift(-first.topLeft), b.shift(-second.topLeft));
          }
          final bodyA = tester.getRect(
            find.byKey(const ValueKey('message-body-first')),
          );
          final bodyB = tester.getRect(
            find.byKey(const ValueKey('message-body-second')),
          );
          expect(bodyA.shift(-first.topLeft), bodyB.shift(-second.topLeft));
          final marker = find.byKey(const ValueKey('read-receipts-\$second'));
          expect(marker, findsOneWidget);
          // The read marker sits at the bottom right of the message, level
          // with the last line, the attachment, or the quote in a reply.
          final lastContent = scenario == 'reply'
              ? tester.getRect(find.byKey(const ValueKey('reply-group-second')))
              : scenario == 'attachment'
              ? tester.getRect(
                  find.ancestor(
                    of: find.descendant(
                      of: decorated,
                      matching: find.text('Attachment preview'),
                    ),
                    matching: find.byWidgetPredicate(
                      (widget) => widget is SizedBox && widget.height == 70,
                    ),
                  ),
                )
              : bodyB;
          final markerRect = tester.getRect(marker);
          expect(markerRect.bottom, moreOrLessEquals(lastContent.bottom));
          expect(markerRect.left, greaterThan(bodyB.right));
          if (scenario != 'plain') {
            expect(markerRect.top, greaterThan(bodyB.top + 18));
          }
          expect(tester.takeException(), isNull);
        }
      },
    );
  }
}
