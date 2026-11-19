import 'package:bloat/features/composer/mention_query.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TextEditingValue value(String text) => TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(offset: text.length),
  );
  test(
    'completion requires a token boundary and preserves surrounding text',
    () {
      expect(mentionQuery(value('mail@example.org')), isNull);
      expect(mentionQuery(value('@alice:example.org')), isNull);
      final input = value('Hello @ali, later')
          .copyWith(selection: const TextSelection.collapsed(offset: 10));
      final query = mentionQuery(input)!;
      expect(query.query, 'ali');
      final result = insertMention(input, query, '@alice:example.org');
      expect(result.text, 'Hello @alice:example.org, later');
      expect(result.selection.extentOffset, 24);
    },
  );
  test(
    'moving the caret through a name or complete Matrix ID leaves it intact',
    () {
      for (final text in ['@alice:example.org', '@alice', '@alice.smith']) {
        for (final offset in [1, 3, 4]) {
          expect(
            mentionQuery(
              value(text)
                  .copyWith(selection: TextSelection.collapsed(offset: offset)),
            ),
            isNull,
            reason: '$text at $offset',
          );
        }
      }
      expect(
        mentionQuery(
          value('@alice:example.org')
              .copyWith(selection: const TextSelection.collapsed(offset: 6)),
        ),
        isNull,
      );
      expect(mentionQuery(value('Hello @ali,')), isNull);
      expect(mentionQuery(value('(@ali'))?.query, 'ali');
    },
  );
  test('IME preedit and selected text never trigger mention completion', () {
    expect(
      mentionQuery(
        value('@ali').copyWith(composing: const TextRange(start: 1, end: 4)),
      ),
      isNull,
    );
    expect(
      mentionQuery(
        value('@ali').copyWith(
          selection: const TextSelection(baseOffset: 1, extentOffset: 4),
        ),
      ),
      isNull,
    );
    expect(mentionQuery(value('Hi @')), (start: 3, end: 4, query: ''));
  });
}
