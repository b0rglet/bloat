import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/member_directory.dart';
import 'package:bloat/features/timeline/timeline_selection.dart';
import 'package:bloat/features/composer/markdown_editing.dart';
import 'package:bloat/features/timeline/inline_code.dart';
import 'package:bloat/features/timeline/message_text.dart';
import 'package:bloat/features/timeline/message_code_block.dart';
import 'package:bloat/platform/external_links.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> showMessage(
  WidgetTester tester, {
  String body = 'plain fallback',
  String? html,
  MemberDirectory? members,
  String? roomId,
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
            members: members,
            roomId: roomId,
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
    'the plain fallback conceals a spoiler when formatting exceeds the parse budget',
    (tester) async {
      for (final suffix in [
        '<i>' * 129,
        '<li>${[for (var i = 0; i < 128; i++) '<b a$i>'].join()}${'<li>x' * 1900}',
        '<br>' * 2049,
        ' ' * 65000,
      ]) {
        await showMessage(
          tester,
          body: 'birthday',
          html: '<span data-mx-spoiler>birthday</span>$suffix',
        );
        expect(
          paragraph(tester).text.toPlainText(),
          isNot(contains('birthday')),
        );
      }
    },
  );
  testWidgets(
    'long flat lists preserve styling and a spoiler remains revealable',
    (tester) async {
      final items = '<li>ordinary</li>' * 130;
      await showMessage(
        tester,
        body: 'ordinary and surprise',
        html: '<span data-mx-spoiler>surprise</span><ul>$items</ul>',
      );
      expect(find.text('[Spoiler — reveal]'), findsOneWidget);
      expect(paragraph(tester).text.toPlainText(), contains('ordinary'));
      expect(paragraph(tester).text.toPlainText(), isNot(contains('surprise')));
      await tester.ensureVisible(find.text('[Spoiler — reveal]'));
      await tester.tap(find.text('[Spoiler — reveal]'));
      await tester.pump();
      expect(paragraph(tester).text.toPlainText(), contains('surprise'));
    },
  );
  testWidgets(
    'long linked lists, many paragraphs and bot tables keep their formatting',
    (tester) async {
      await showMessage(
        tester,
        html:
            '<ul>${[for (var i = 0; i < 65; i++) '<li><a href="https://example.org/$i">item $i</a></li>'].join()}</ul>',
      );
      var text = paragraph(tester).text.toPlainText();
      expect(text, isNot(contains('plain fallback')));
      expect('• '.allMatches(text), hasLength(65));
      expect(text, contains('• item 64'));
      // The renderer links at most 32 targets per message.
      expect(
        spans(paragraph(tester).text).where((s) => s.recognizer != null),
        hasLength(32),
      );

      await showMessage(
        tester,
        html: [
          for (var i = 0; i < 65; i++)
            '<p>paragraph $i with <strong>bold</strong> text</p>',
        ].join(),
      );
      text = paragraph(tester).text.toPlainText();
      expect(text, contains('paragraph 64 with bold text'));
      expect(
        spans(paragraph(tester).text).where(
          (s) => s.text == 'bold' && s.style?.fontWeight == FontWeight.w600,
        ),
        hasLength(65),
      );

      await showMessage(
        tester,
        html:
            '<table><thead><tr>${[for (var c = 0; c < 5; c++) '<th>head $c</th>'].join()}</tr></thead><tbody>'
            '${[
              for (var r = 0; r < 30; r++) '<tr>${[for (var c = 0; c < 5; c++) '<td><code>r$r c$c</code></td>'].join()}</tr>',
            ].join()}'
            '</tbody></table>',
      );
      text = paragraph(tester).text.toPlainText();
      expect(text, contains('head 4'));
      expect(text, contains('r29 c4'));
      expect(text, isNot(contains('Additional formatting omitted')));
      // Every cell is text in the code font; the first 32 get a box.
      expect(
        spans(paragraph(tester).text).where(
          (s) => s.style?.fontFamily == bloatMonospaceFamily && s.text != null,
        ),
        hasLength(150),
      );
      expect(
        spans(paragraph(tester).text).whereType<InlineCodeSpan>(),
        hasLength(32),
      );
      expect(
        tester
            .renderObject<RenderInlineCodeBoxes>(find.byType(InlineCodeBoxes))
            .fragments(),
        hasLength(32),
      );
    },
  );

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
      expect(
        spans(paragraph(tester).text)
            .whereType<InlineCodeSpan>()
            .single
            .toPlainText(),
        '////',
      );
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
    'plain and rich mentions use room display names and open their own identities',
    (tester) async {
      final opened = <String>[], loads = <(String, String)>[];
      final members = MemberDirectory(
        loadProfile: (room, user) async {
          loads.add((room, user));
          return (name: 'Ada Lovelace ($user)', avatarKey: null);
        },
        loadThumbnail: (_, _, _) async => null,
      );
      await showMessage(
        tester,
        html:
            '<p>Hi @ada:remote.test and '
            '<a href="matrix:u/alice%3Aremote.test">Old name</a>. '
            '<code>@sample:remote.test</code> email@example.org</p>',
        members: members,
        roomId: '!one:test',
        matrix: opened.add,
      );
      await tester.pumpAndSettle();
      final names = find.text('@Ada Lovelace');
      expect(names, findsNWidgets(2));
      expect(loads, [
        ('!one:test', '@ada:remote.test'),
        ('!one:test', '@alice:remote.test'),
      ]);
      for (final index in [0, 1]) {
        final chip = find.ancestor(
          of: names.at(index),
          matching: find.byType(CupertinoButton),
        );
        final bounds = tester.getRect(chip),
            text = tester.getRect(names.at(index));
        expect(bounds.left, lessThan(text.left));
        expect(bounds.top, lessThan(text.top));
        expect(
          tester.widget<CupertinoButton>(chip).mouseCursor,
          SystemMouseCursors.click,
        );
        await tester.tapAt(Offset(bounds.left + 1, bounds.center.dy));
        await tester.pump();
      }
      expect(opened, [
        'https://matrix.to/#/%40ada%3Aremote.test',
        'matrix:u/alice%3Aremote.test',
      ]);
    },
  );

  testWidgets('a Matrix link label cannot hide the room it opens', (
    tester,
  ) async {
    await showMessage(
      tester,
      html:
          '<a href="https://matrix.to/#/!XyZ:matrix.org?via=matrix.org">#official-support:matrix.org</a> '
          '<a href="https://matrix.to/#/%23rust:matrix.org">#rust:matrix.org</a> '
          '<a href="https://matrix.to/#/%23rust:matrix.org/\$event:matrix.org">this message</a> '
          '<a href="matrix:r/rust:matrix.org">rust room</a> '
          '<a href="matrix:room/evil:attacker.org">#help:matrix.org</a> '
          '<a href="matrix:future/thing">#news:matrix.org</a>',
      matrix: (_) {},
    );
    final text = paragraph(tester).text.toPlainText();
    expect(text, contains('#official-support:matrix.org (!XyZ:matrix.org)'));
    expect(text, contains('this message (#rust:matrix.org)'));
    expect(text, contains('rust room (#rust:matrix.org)'));
    // The long form of an alias URI, and a link whose room is not
    // recognized, which shows the link itself.
    expect(text, contains('#help:matrix.org (#evil:attacker.org)'));
    expect(text, contains('#news:matrix.org (matrix:future/thing)'));
    // A label that already names the room needs no suffix.
    expect(text, isNot(contains('#rust:matrix.org (#rust:matrix.org)')));
  });

  testWidgets('a late profile from another room cannot relabel a mention', (
    tester,
  ) async {
    final old = Completer<MemberProfile>();
    final members = MemberDirectory(
      loadProfile: (room, user) => room == '!old:test'
          ? old.future
          : Future.value((name: '@New name', avatarKey: null)),
      loadThumbnail: (_, _, _) async => null,
    );
    Future<void> show(String room) => showMessage(
      tester,
      body: 'Hi https://matrix.to/#/%40ada%3Aexample.org',
      roomId: room,
      members: members,
      matrix: (_) {},
    );
    await show('!old:test');
    expect(find.text('@ada:example.org'), findsOneWidget);
    await show('!new:test');
    await tester.pumpAndSettle();
    old.complete((name: 'Stale name', avatarKey: null));
    await tester.pumpAndSettle();
    expect(find.text('@New name'), findsOneWidget);
    expect(find.text('@Stale name'), findsNothing);
  });

  testWidgets(
    'an unavailable profile preserves a named mention and its target',
    (tester) async {
      final opened = <String>[];
      final members = MemberDirectory(
        loadProfile: (_, _) async => throw StateError('unavailable'),
        loadThumbnail: (_, _, _) async => null,
      );
      await showMessage(
        tester,
        html:
            '<a href="matrix:u/ada:remote.test">Historical name</a> '
            '<a href="matrix:u/sam:remote.test">@other:remote.test</a>',
        roomId: '!room:test',
        members: members,
        matrix: opened.add,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('@Historical name'));
      await tester.tap(find.text('@sam:remote.test'));
      expect(find.text('@other:remote.test'), findsNothing);
      expect(opened, ['matrix:u/ada:remote.test', 'matrix:u/sam:remote.test']);
    },
  );

  testWidgets(
    'selecting a wrapped timeline message copies inline mentions in order',
    (tester) async {
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = call.arguments['text'] as String?;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      final opened = <String>[];
      final members = MemberDirectory(
        loadProfile: (_, _) async => (name: 'Ada', avatarKey: null),
        loadThumbnail: (_, _, _) async => null,
      );
      await tester.pumpWidget(
        BloatApplication(
          home: Center(
            child: SizedBox(
              width: 170,
              child: TimelineSelectionArea(
                child: TimelineSelection(
                  messageIds: const ['m'],
                  child: TimelineSelectionRow(
                    messageId: 'm',
                    child: MessageText(
                      body: 'Hello @ada:r, before the second @ada:r and after.',
                      style: const TextStyle(fontSize: 14),
                      members: members,
                      roomId: '!r:t',
                      onMessageLink: opened.add,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final region = tester.state<SelectableRegionState>(
        find.byType(SelectableRegion),
      );
      region.selectAll(SelectionChangedCause.keyboard);
      await tester.pump();
      region.contextMenuButtonItems
          .singleWhere((item) => item.type == ContextMenuButtonType.copy)
          .onPressed!();
      await tester.pumpAndSettle();
      expect(copied, 'Hello @Ada, before the second @Ada and after.');
      expect(opened, isEmpty);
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
            '<object>EXECUTE</object><audio>STYLES</audio><img src="https://tracker.test/pixel">'
            '<embed src="https://tracker.test"><mx-reply>OLD QUOTE</mx-reply>',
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

  testWidgets('script and raw-text elements fall back to the plain body', (
    tester,
  ) async {
    for (final markup in [
      '<p><strong>Bold</strong></p><script>EXECUTE</script>',
      '<p><strong>Bold</strong></p><style>STYLES</style>',
      '<p><strong>Bold</strong></p><iframe src="https://tracker.test"></iframe>',
    ]) {
      await showMessage(tester, body: 'plain body', html: markup);
      final text = paragraph(tester).text.toPlainText();
      expect(text, 'plain body', reason: markup);
    }
  });

  testWidgets(
    'unsafe anchors are inert and named links expose destination host',
    (tester) async {
      final opened = <String>[];
      await showMessage(
        tester,
        web: opened.add,
        html:
            '<a href="javascript:alert(1)">script</a> <a href="file:///tmp/x">file</a> '
            '<a href="https://elsewhere.test/path"><object>HIDDEN</object>https://trusted.test</a>'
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

  testWidgets(
    'paragraphs keep one blank line and lists follow the line before them',
    (tester) async {
      for (final (html, expected) in [
        ('<p>a</p><p>b</p>', 'a\n\nb'),
        (
          '<p>Checklist:</p><ul><li>run</li><li>check</li></ul>',
          'Checklist:\n• run\n• check',
        ),
        // Markdown renderers put newlines between block tags.
        (
          '<p>Checklist:</p>\n<ul>\n<li>run</li>\n<li>check</li>\n</ul>\n'
              '<p>after</p>\n',
          'Checklist:\n• run\n• check\n\nafter',
        ),
        (
          '<ol><li>First</li><li>Second<ul><li>Nested</li></ul></li>'
              '<li>Third</li></ol>',
          // The placeholder indents the nested item.
          '1. First\n2. Second\n￼• Nested\n3. Third',
        ),
        // A loose list wraps each item in a paragraph.
        (
          '<ul>\n<li>\n<p>one</p>\n</li>\n<li>\n<p>two</p>\n</li>\n</ul>\n'
              '<p>after</p>',
          '• one\n• two\n\nafter',
        ),
        ('<h2>Notes</h2><ul><li>a</li></ul>', 'Notes\n• a'),
        ('<ul><li>a</li></ul><ol><li>b</li></ol>', '• a\n1. b'),
        (
          '<blockquote><p>q</p><ul><li>x</li></ul></blockquote><p>after</p>',
          'q\n• x\n\nafter',
        ),
        (
          '<table><tr><td>a</td><td>b</td></tr><tr><td>c</td><td>d</td></tr>'
              '</table><p>after</p>',
          'a  b  \nc  d  \n\nafter',
        ),
        ('<p>a</p><hr><p>b</p>', 'a\n\n────────\n\nb'),
        ('<p>a<br>b</p><p>c</p>', 'a\nb\n\nc'),
      ]) {
        await showMessage(tester, html: html);
        expect(paragraph(tester).text.toPlainText(), expected, reason: html);
      }
    },
  );

  testWidgets('nested lists and the other lines of an item start at its text', (
    tester,
  ) async {
    // The left edge of the first glyph of [needle] after [from].
    double left(String needle, {String from = '', RenderParagraph? within}) {
      final render = within ?? paragraph(tester);
      final text = render.text.toPlainText();
      final start = text.indexOf(needle, text.indexOf(from));
      expect(start, isNonNegative, reason: 'Shows $needle in $text');
      return render
          .getBoxesForSelection(
            TextSelection(baseOffset: start, extentOffset: start + 1),
          )
          .first
          .left;
    }

    for (final scale in [1.0, 1.5]) {
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final reason = 'text scale $scale';

      await showMessage(
        tester,
        html:
            '<ol><li>First</li><li>Second<ul><li>Nested<ul><li>Deeper</li>'
            '</ul></li></ul></li><li>Third</li></ol>',
      );
      expect(left('1.'), 0, reason: reason);
      expect(left('3.'), 0, reason: reason);
      // Each nested bullet starts where its parent item's text does.
      expect(left('•', from: 'Second') - left('Second'), 0, reason: reason);
      expect(left('Nested'), greaterThan(left('•', from: 'Second')));
      expect(left('•', from: 'Nested') - left('Nested'), 0, reason: reason);
      expect(left('Deeper'), greaterThan(left('•', from: 'Nested')));
      final nested = paragraph(tester).size.height;
      await showMessage(
        tester,
        html:
            '<ol><li>First</li><li>Second</li><li>Nested</li><li>Deeper</li>'
            '<li>Third</li></ol>',
      );
      expect(
        nested,
        paragraph(tester).size.height,
        reason: 'The indent keeps the line height. $reason',
      );

      for (final (html, line, item) in [
        // A loose item's second paragraph.
        ('<ul><li><p>one</p><p>more</p></li></ul>', 'more', 'one'),
        ('<ul><li>one<br>more</li></ul>', 'more', 'one'),
        // The item's text after a nested list.
        ('<ul><li>one<ul><li>x</li></ul>more</li></ul>', 'more', 'one'),
        ('<ol><li>one<blockquote>more</blockquote></li></ol>', 'more', 'one'),
        // A list directly in a list, which some editors write.
        ('<ul><li>one</li><ul><li>more</li></ul></ul>', '•', 'one'),
      ]) {
        await showMessage(tester, html: html);
        expect(
          left(line, from: 'one\n') - left(item),
          0,
          reason: '$html, $reason',
        );
      }

      // A code block in an item starts at the item's text. The paragraph
      // before it ends at its last line, and the item continues after it.
      await showMessage(
        tester,
        html:
            '<ol><li><p>Run:</p><pre><code>flutter test</code></pre>'
            '<p>then</p></li><li>Next</li></ol>',
      );
      final run = paragraph(tester);
      expect(run.text.toPlainText(), '1. Run:');
      double global(String needle, RenderParagraph render) =>
          render.localToGlobal(Offset(left(needle, within: render), 0)).dx;
      final itemText = global('Run', run);
      expect(
        tester.getTopLeft(find.byType(MessageCodeBlock)).dx - itemText,
        0,
        reason: reason,
      );
      final rest = find
          .descendant(
            of: find.byType(MessageText),
            matching: find.byType(RichText),
          )
          .evaluate()
          .map((element) => element.renderObject! as RenderParagraph)
          .firstWhere((render) => render.text.toPlainText().contains('then'));
      expect(rest.text.toPlainText(), '￼then\n2. Next');
      expect(global('then', rest) - itemText, 0, reason: reason);
      expect(global('2.', rest), global('1.', run), reason: reason);
    }
  });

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

  testWidgets('long punctuation runs do not stall link detection', (
    tester,
  ) async {
    final run = '!' * 20000;
    for (final body in [run, 'https://example.org/${run}a', '$run:a']) {
      final watch = Stopwatch()..start();
      await showMessage(tester, body: body);
      // Each of these took more than fifteen seconds before the linear scan.
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      expect(paragraph(tester).text.toPlainText(), body);
    }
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
