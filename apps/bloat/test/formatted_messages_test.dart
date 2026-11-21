import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/features/composer/markdown_editing.dart';
import 'package:bloat/features/timeline/message_text.dart';
import 'package:bloat/features/timeline/message_code_block.dart';
import 'package:bloat/platform/external_links.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> showMessage(
  WidgetTester tester, {
  String body = 'plain fallback',
  String? html,
  ValueChanged<String>? web,
  ValueChanged<String>? matrix,
}) => tester.pumpWidget(
  BloatApplication(
    home: CupertinoPageScaffold(
      child: Center(
        child: SizedBox(
          width: 700,
          child: MessageText(
            key: const ValueKey('message'),
            body: body,
            formattedBody: html,
            style: const TextStyle(fontSize: 14),
            onWebLink: web,
            onMessageLink: matrix,
          ),
        ),
      ),
    ),
  ),
);

RenderParagraph paragraph(WidgetTester tester) =>
    tester.renderObject<RenderParagraph>(
      find
          .descendant(
            of: find.byType(MessageText),
            matching: find.byType(RichText),
          )
          .first,
    );

Iterable<TextSpan> spans(InlineSpan value) sync* {
  if (value is TextSpan) {
    yield value;
    for (final child in value.children ?? <InlineSpan>[]) {
      yield* spans(child);
    }
  }
}

void main() {
  testWidgets(
    'forward separators disappear without altering links or literal slashes',
    (tester) async {
      const link = 'https://example.org/one/two';
      for (final html in [
        null,
        '<p>/////</p><p><strong>News</strong> <a href="$link">$link</a></p>',
        '<em>///</em><br><br><strong>News</strong> <a href="$link">$link</a>',
      ]) {
        await showMessage(tester, body: '/////\r\n\r\nNews $link', html: html);
        expect(paragraph(tester).text.toPlainText(), 'News $link');
        expect(
          spans(paragraph(tester).text).where((s) => s.recognizer != null),
          hasLength(1),
        );
      }
      for (final body in [
        '////',
        '/usr/bin/tool\noutput',
        '/// docs\nmore',
        'a\n////\nb',
        '//\nhello',
      ]) {
        await showMessage(tester, body: body);
        expect(paragraph(tester).text.toPlainText(), body);
      }
      await showMessage(tester, html: '<code>////</code><br>example');
      expect(paragraph(tester).text.toPlainText(), '////\nexample');
      await showMessage(tester, html: '<pre><code>////\nexample</code></pre>');
      expect(
        tester.widget<MessageCodeBlock>(find.byType(MessageCodeBlock)).code,
        '////\nexample',
      );
    },
  );

  test(
    'external links accept web URLs but never commands, files or credentials',
    () {
      for (final input in [
        'file:///etc/passwd',
        'javascript:alert(1)',
        'data:text/html,x',
        'https://good.test@evil.test/',
        'https://x.test/\ncommand',
        'https:///',
      ]) {
        expect(externalWebUri(input), isNull, reason: input);
      }
      expect(
        externalWebUri('https://example.org/a?q=b#c')?.host,
        'example.org',
      );
    },
  );

  testWidgets('web URLs open only on click; Matrix links stay internal', (
    tester,
  ) async {
    final web = <String>[], matrix = <String>[];
    await showMessage(
      tester,
      body: 'See (https://example.org/a_(b)). matrix:r/example.org',
      web: web.add,
      matrix: matrix.add,
    );
    expect(web, isEmpty);
    final links = spans(paragraph(tester).text)
        .where((s) => s.recognizer != null)
        .toList();
    expect(links.map((s) => s.text), [
      'https://example.org/a_(b)',
      'matrix:r/example.org',
    ]);
    for (final span in links) {
      (span.recognizer! as TapGestureRecognizer).onTap!();
    }
    expect(web, ['https://example.org/a_(b)']);
    expect(matrix, ['matrix:r/example.org']);
  });

  testWidgets(
    'Matrix mentions stand out and target the linked identity in plain and rich messages',
    (tester) async {
      final opened = <String>[];
      await showMessage(
        tester,
        html:
            '<p>Hi @ada:remote.test and '
            '<a href="matrix:u/alice%3Aremote.test">Alice</a>. '
            '<code>@sample:remote.test</code> email@example.org</p>',
        matrix: opened.add,
      );
      final links = spans(paragraph(tester).text)
          .where((s) => s.recognizer != null)
          .toList();
      expect(links.map((s) => s.text), ['@ada:remote.test', 'Alice']);
      for (final span in links) {
        expect(span.style?.backgroundColor, isNotNull);
        expect(span.style?.fontWeight, FontWeight.w600);
        expect(span.mouseCursor, SystemMouseCursors.click);
        (span.recognizer! as TapGestureRecognizer).onTap!();
      }
      expect(opened, [
        'https://matrix.to/#/%40ada%3Aremote.test',
        'matrix:u/alice%3Aremote.test',
      ]);
    },
  );

  testWidgets(
    'room aliases and Element links retain the event and federation routes',
    (tester) async {
      final opened = <String>[], web = <String>[];
      await showMessage(
        tester,
        body:
            r'In #support:other.test see https://app.element.io/#/room/!r:other.test/$e?via=a.test&thread_root_id=x&via=b.test. '
            'Also https://chat.example:8443/element/#/room/%23help%3Aremote.test and https://example.org/#/room/conference.',
        matrix: opened.add,
        web: web.add,
      );
      final links = spans(paragraph(tester).text)
          .where((s) => s.recognizer != null);
      for (final span in links) {
        (span.recognizer! as TapGestureRecognizer).onTap!();
      }
      expect(opened, [
        'https://matrix.to/#/%23support%3Aother.test',
        r'https://matrix.to/#/!r:other.test/$e?via=a.test&via=b.test',
        'https://matrix.to/#/%23help%3Aremote.test',
      ]);
      expect(web, ['https://example.org/#/room/conference']);
    },
  );

  testWidgets(
    'allowed formatting preserves text without loading active content',
    (tester) async {
      await showMessage(
        tester,
        html:
            '<p><strong>Bold</strong> <em>italic</em> <s>gone</s></p>'
            '<ul><li>one</li><li>two</li></ul><pre><code>a\n  b</code></pre>'
            '<script>EXECUTE</script><style>STYLES</style><img src="https://tracker.test/pixel">'
            '<iframe src="https://tracker.test"></iframe><mx-reply>OLD QUOTE</mx-reply>',
      );
      final text = paragraph(tester).text.toPlainText();
      expect(text, contains('Bold italic gone'));
      expect(text, contains('• one'));
      expect(
        tester.widget<MessageCodeBlock>(find.byType(MessageCodeBlock)).code,
        'a\n  b',
      );
      for (final value in ['EXECUTE', 'STYLES', 'OLD QUOTE']) {
        expect(text, isNot(contains(value)));
      }
      expect(
        spans(paragraph(tester).text)
            .firstWhere((s) => s.text == 'Bold')
            .style
            ?.fontWeight,
        FontWeight.w600,
      );
      expect(find.byType(Image), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a row rebuild during a link click preserves the active gesture',
    (tester) async {
      final old = <String>[], current = <String>[];
      const html = '<a href="https://example.org">https://example.org</a>';
      await showMessage(tester, html: html, web: old.add);
      final target = find
          .descendant(
            of: find.byType(MessageText),
            matching: find.byType(RichText),
          )
          .first;
      final gesture = await tester.startGesture(
        tester.getTopLeft(target) + const Offset(5, 7),
      );
      await showMessage(tester, html: html, web: current.add);
      await gesture.up();
      await tester.pump();
      expect(old, isEmpty);
      expect(current, ['https://example.org']);
    },
  );

  testWidgets(
    'unsafe anchors are inert and named links expose destination host',
    (tester) async {
      final opened = <String>[];
      await showMessage(
        tester,
        web: opened.add,
        html:
            '<a href="javascript:alert(1)">script</a> <a href="file:///tmp/x">file</a> '
            '<a href="https://elsewhere.test/path"><script>HIDDEN</script>https://trusted.test</a>'
            '<pre><a href="https://code.test">literal</a></pre>',
      );
      final links = spans(paragraph(tester).text)
          .where((s) => s.recognizer != null)
          .toList();
      expect(links, hasLength(1));
      expect(links.single.text, 'https://trusted.test (elsewhere.test)');
      (links.single.recognizer! as TapGestureRecognizer).onTap!();
      expect(opened, ['https://elsewhere.test/path']);
      expect(paragraph(tester).text.toPlainText(), isNot(contains('HIDDEN')));
    },
  );

  testWidgets(
    'empty formatting falls back and ordered lists retain numbering',
    (tester) async {
      await showMessage(tester, body: 'Still readable', html: '<p> </p><img>');
      expect(paragraph(tester).text.toPlainText(), 'Still readable');
      await showMessage(
        tester,
        html: '<ol><li>First</li><li>Second<ul><li>Nested</li></ul></li><li>Third</li></ol>',
      );
      final text = paragraph(tester).text.toPlainText();
      expect(text, contains('1. First'));
      expect(text, contains('2. Second'));
      expect(text, contains('• Nested'));
      expect(text, contains('3. Third'));
    },
  );

  testWidgets('excess closing brackets stay outside a web link', (
    tester,
  ) async {
    final suffix = ')' * 3000;
    await showMessage(tester, body: 'https://example.org/a_(b)$suffix');
    final links = spans(paragraph(tester).text)
        .where((span) => span.recognizer != null)
        .toList();
    expect(links.single.text, 'https://example.org/a_(b)');
    expect(
      paragraph(tester).text.toPlainText(),
      'https://example.org/a_(b)$suffix',
    );
  });

  testWidgets('spoilers hide nested content and keep independent reveal state', (
    tester,
  ) async {
    const html =
        '<span data-mx-spoiler="outer">OUTER <span data-mx-spoiler="inner">INNER</span></span>'
        ' <a href="https://example.org"><span data-mx-spoiler="second">SECOND</span></a>';
    await showMessage(tester, html: html);
    expect(paragraph(tester).text.toPlainText(), isNot(contains('INNER')));
    await tester.tap(find.text('[Spoiler: second — reveal]'));
    await tester.pump();
    expect(paragraph(tester).text.toPlainText(), contains('SECOND'));
    await tester.tap(find.text('[Spoiler: outer — reveal]'));
    await tester.pump();
    expect(paragraph(tester).text.toPlainText(), contains('OUTER'));
    expect(paragraph(tester).text.toPlainText(), isNot(contains('INNER')));
    expect(find.text('[Spoiler: inner — reveal]'), findsOneWidget);
    await showMessage(
      tester,
      html: '<span data-mx-spoiler="outer">EDITED SECRET</span>',
    );
    expect(
      paragraph(tester).text.toPlainText(),
      isNot(contains('EDITED SECRET')),
    );
    expect(tester.takeException(), isNull);
  });

  test(
    'formatting edits the selection and respects active IME composition',
    () {
      const value = TextEditingValue(
        text: 'before word after',
        selection: TextSelection(baseOffset: 7, extentOffset: 11),
      );
      final bold = formatMessageSelection(value, MessageFormat.bold);
      expect(bold.text, 'before **word** after');
      expect(bold.selection.textInside(bold.text), 'word');
      expect(
        formatMessageSelection(
          const TextEditingValue(
            text: 'foobarbaz',
            selection: TextSelection(baseOffset: 3, extentOffset: 6),
          ),
          MessageFormat.italic,
        ).text,
        'foo*bar*baz',
      );
      final block = formatMessageSelection(value, MessageFormat.codeBlock);
      expect(block.text, 'before \n```\nword\n```\n after');
      final composing = value.copyWith(
        composing: const TextRange(start: 7, end: 11),
      );
      expect(
        formatMessageSelection(composing, MessageFormat.italic),
        composing,
      );
      const ticks = TextEditingValue(
        text: '```inside```',
        selection: TextSelection(baseOffset: 0, extentOffset: 12),
      );
      expect(
        formatMessageSelection(ticks, MessageFormat.codeBlock).text,
        '````\n```inside```\n````',
      );
    },
  );
}
