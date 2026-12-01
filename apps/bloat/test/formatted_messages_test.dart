import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/member_directory.dart';
import 'package:bloat/features/timeline/timeline_selection.dart';
import 'package:bloat/features/composer/markdown_editing.dart';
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
      // The first 32 cells are chips; the rest stay text in the code font.
      expect(find.byType(MessageInlineCode), findsNWidgets(32));
      expect(
        spans(paragraph(tester).text).where(
          (s) => s.style?.fontFamily == bloatMonospaceFamily && s.text != null,
        ),
        hasLength(150 - 32),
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
        tester.widget<MessageInlineCode>(find.byType(MessageInlineCode)).code,
        '////',
      );
      expect(paragraph(tester).text.toPlainText(), '￼\nexample');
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
    // The destination is drawn in a left-to-right isolate.
    final text = paragraph(tester).text
        .toPlainText()
        .replaceAll(RegExp('[\u2066\u2069]'), '');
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
    'direction controls cannot reverse the destination a named link shows',
    (tester) async {
      // Lays out [needle] and reports whether its characters are drawn left
      // to right in their logical order, as the destination must be read.
      bool drawnInOrder(String needle) {
        final render = paragraph(tester);
        final start = render.text.toPlainText().indexOf(needle);
        expect(start, isNonNegative, reason: 'Shows $needle');
        final lefts = [
          for (var i = start; i < start + needle.length; i++)
            render
                .getBoxesForSelection(
                  TextSelection(baseOffset: i, extentOffset: i + 1),
                )
                .single
                .left,
        ];
        for (var i = 1; i < lefts.length; i++) {
          if (lefts[i] <= lefts[i - 1]) return false;
        }
        return true;
      }

      for (final html in [
        // An unterminated override in the label would otherwise draw this
        // host as "ten.live.google.com".
        '<a href="https://moc.elgoog.evil.net/login">Sign in \u202e</a>'
            '\u202c to keep your account',
        // An override before the link reverses a pre-reversed label and the
        // host Bloat appends to it.
        '\u202e<a href="https://moc.elgoog.evil.net/login">ni ngiS</a>'
            '\u202c to keep your account',
        // Right-to-left isolates and embeddings in the label.
        '<a href="https://moc.elgoog.evil.net/login">Sign in \u2067</a>',
        '<a href="https://moc.elgoog.evil.net/login">Sign in \u202b</a>',
      ]) {
        await showMessage(tester, html: html, web: (_) {});
        expect(drawnInOrder('moc.elgoog.evil.net'), isTrue, reason: html);
      }
      for (final (html, room) in [
        ('<a href="matrix:r/rust:evil.net">Rust \u202e</a>', '#rust:evil.net'),
        // A direction control inside the room cannot end Bloat's isolate.
        (
          '<a href="matrix:r/sup%E2%81%A9port:evil.net">Help \u202e</a>',
          '#support:evil.net',
        ),
      ]) {
        await showMessage(tester, html: html, matrix: (_) {});
        expect(drawnInOrder(room), isTrue, reason: html);
      }
    },
  );

  testWidgets(
    'a copied named link leaves out the isolate Bloat draws around its destination',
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
      Future<void> copy() async {
        tester
            .state<SelectableRegionState>(find.byType(SelectableRegion))
            .contextMenuButtonItems
            .singleWhere((item) => item.type == ContextMenuButtonType.copy)
            .onPressed!();
        await tester.pumpAndSettle();
      }

      // The sender's own override, pop and right-to-left isolate stay.
      const prose =
          '<a href="https://moc.elgoog.evil.net/login">Sign in \u202e</a>'
          '\u202c and <a href="matrix:r/rust:evil.net">Rust</a>, '
          'from \u2067\u05e9\u05dc\u05d5\u05dd\u2069';
      for (final code in [false, true]) {
        await tester.pumpWidget(
          BloatApplication(
            home: CupertinoPageScaffold(
              child: BloatSelectionArea(
                child: MessageText(
                  // A fresh body each time: one that loses its code block
                  // while selected trips a framework assertion (unrelated).
                  key: ValueKey(code),
                  body: 'plain fallback',
                  formattedBody: code
                      ? '<p>$prose</p><pre><code>x</code></pre>'
                      : prose,
                  style: const TextStyle(fontSize: 14),
                  onWebLink: (_) {},
                  onMessageLink: (_) {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          paragraph(tester).text.toPlainText(),
          contains('Sign in \u202e \u2066(moc.elgoog.evil.net)\u2069'),
          reason: 'The destination is still drawn in its isolate.',
        );
        tester
            .state<SelectableRegionState>(find.byType(SelectableRegion))
            .selectAll(SelectionChangedCause.keyboard);
        await tester.pump();
        await copy();
        expect(
          copied,
          'Sign in \u202e (moc.elgoog.evil.net)\u202c and '
          'Rust (#rust:evil.net), from \u2067\u05e9\u05dc\u05d5\u05dd\u2069'
          '${code ? '\nx' : ''}',
          reason: 'code=$code',
        );
      }

      // A selection that ends inside the destination leaves no mark either.
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: BloatSelectionArea(
              child: MessageText(
                key: const ValueKey('partial'),
                body: 'plain fallback',
                formattedBody: prose,
                style: const TextStyle(fontSize: 14),
                onWebLink: (_) {},
                onMessageLink: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final render = paragraph(tester);
      Offset caret(int offset) => render.localToGlobal(
        render.getOffsetForCaret(TextPosition(offset: offset), Rect.zero) +
            const Offset(0, 8),
      );
      final inside = render.text.toPlainText().indexOf('elgoog') + 2;
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: caret(0));
      await mouse.down(caret(0));
      await mouse.moveTo(caret(inside));
      await mouse.up();
      await tester.pumpAndSettle();
      copied = null;
      await copy();
      expect(copied, startsWith('Sign in \u202e (moc.el'));
      expect(copied, isNot(contains('\u2066')));
      expect(copied, isNot(contains('\u2069')));
      await mouse.removePointer();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets('copies keep the direction controls the sender wrote', (
    tester,
  ) async {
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
    // An isolate the sender typed around "(a)", a pop at the start of the
    // copy and an isolate at its end.
    const typed = '\u2069x = "\u2066(a)\u2069"\u2066';
    const code = 'y = "\u2066(b)\u2069"';
    for (final (name, body, html, expected) in [
      ('plain body', typed, null, typed),
      ('formatted', 'fallback', '<p>$typed</p>', typed),
      (
        'code block',
        'fallback',
        '<p>$typed</p><pre><code>$code</code></pre>',
        '$typed\n$code',
      ),
      // Only the isolate around the destination Bloat appended goes.
      (
        'named link',
        'fallback',
        '<a href="https://example.org/x">Docs</a> and $typed',
        'Docs (example.org) and $typed',
      ),
    ]) {
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: BloatSelectionArea(
              child: MessageText(
                key: ValueKey(name),
                body: body,
                formattedBody: html,
                style: const TextStyle(fontSize: 14),
                onWebLink: (_) {},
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
      copied = null;
      region.contextMenuButtonItems
          .singleWhere((item) => item.type == ContextMenuButtonType.copy)
          .onPressed!();
      await tester.pumpAndSettle();
      expect(copied, expected, reason: name);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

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
      expect(
        links.single.text,
        'https://trusted.test \u2066(elsewhere.test)\u2069',
      );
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

  testWidgets('ordered lists number their items from the start attribute', (
    tester,
  ) async {
    // Markdown emits start=N for a list that begins at N, or resumes after
    // an interrupting paragraph.
    await showMessage(
      tester,
      html:
          '<ol start="3"><li>Restart the server</li></ol>'
          '<p>Then</p><ol start="2"><li>a</li><li>b<ol><li>inner</li></ol></li></ol>'
          '<ol start="-1"><li>below zero</li></ol>'
          '<ol start="9223372036854775807"><li>huge</li><li>next</li></ol>'
          '<ol start="x"><li>invalid</li></ol>'
          // HTML's rules for parsing integers: ASCII whitespace, a sign and
          // the leading digits; anything else keeps 1.
          '<ol start="0x10"><li>hex</li></ol>'
          '<ol start="\t+7"><li>signed</li></ol>'
          '<ol start="3rd"><li>suffix</li></ol>'
          '<ol start="\u00a05"><li>no-break space</li></ol>'
          '<ol start="99999999999999999999"><li>overflow</li></ol>',
    );
    final text = paragraph(tester).text.toPlainText();
    expect(text, contains('3. Restart the server'));
    expect(text, contains('2. a'));
    expect(text, contains('3. b'));
    expect(text, contains('1. inner'));
    expect(text, contains('-1. below zero'));
    // A huge start is clamped so later items cannot overflow.
    expect(text, contains('999999999. huge'));
    expect(text, contains('1000000000. next'));
    expect(text, contains('1. invalid'));
    expect(text, contains('\n0. hex'));
    expect(text, contains('\n7. signed'));
    expect(text, contains('\n3. suffix'));
    expect(text, contains('\n1. no-break space'));
    expect(text, contains('\n999999999. overflow'));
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
