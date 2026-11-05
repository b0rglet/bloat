import 'package:bloat/app/native_widgets.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:bloat/features/timeline/message_text.dart';

void main() {
  testWidgets('an available quoted reply opens its original event', (
    tester,
  ) async {
    var jumped = false;
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: MessageRow(
            message: ChatMessage(
              id: 'reply',
              senderId: '@a:test',
              senderName: 'A',
              body: 'Reply',
              timestamp: DateTime(2026),
              reply: const ReplyPreview(
                eventId: r'$original',
                senderId: '@b:test',
                senderName: 'B',
                body: 'Original',
                unavailable: false,
              ),
            ),
            usernameColumnWidth: 100,
            onJumpToReply: () => jumped = true,
          ),
        ),
      ),
    );
    await tester.tap(find.text('Original'));
    expect(jumped, isTrue);
  });

  testWidgets(
    'Matrix links preserve punctuation and use the current callback after a rebuild',
    (tester) async {
      final opened = <String>[];
      const link = r'https://matrix.to/#/!r:test/$event';
      Future<void> show(String prefix, {String body = '$link.'}) =>
          tester.pumpWidget(
            BloatApplication(
              home: CupertinoPageScaffold(
                child: Center(
                  child: SizedBox(
                    width: 600,
                    child: MessageText(
                      body: body,
                      style: const TextStyle(fontSize: 14),
                      onMessageLink: (value) => opened.add('$prefix$value'),
                    ),
                  ),
                ),
              ),
            ),
          );
      Future<void> tapLink() async {
        final paragraph = tester.renderObject<RenderParagraph>(
          find.descendant(
            of: find.byType(MessageText),
            matching: find.byType(RichText),
          ),
        );
        final box = paragraph
            .getBoxesForSelection(
              const TextSelection(baseOffset: 0, extentOffset: 5),
            )
            .first
            .toRect();
        await tester.tapAt(paragraph.localToGlobal(box.center));
      }

      await show('first:');
      await tapLink();
      await show('second:');
      await tapLink();
      expect(opened, ['first:$link', 'second:$link']);
      expect(find.text('$link.'), findsOneWidget);
      await show('third:', body: 'No link');
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    },
  );
}
