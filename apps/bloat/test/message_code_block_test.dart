import 'dart:io';
import 'dart:ui' as ui;

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/features/timeline/code_highlighting.dart';
import 'package:bloat/features/timeline/inline_code.dart';
import 'package:bloat/features/timeline/message_code_block.dart';
import 'package:bloat/features/timeline/message_text.dart';
import 'package:bloat/features/timeline/timeline_selection.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const sample = 'void main() {\n  print("hello");\n\n  return;\n}';
const longCommand =
    'dart run tool/verify_native.dart --target x86_64-pc-windows-msvc '
    '--target aarch64-pc-windows-msvc --offline';
const codeFinder = ValueKey('code-source');

Future<void> waitForHighlight(WidgetTester tester) async {
  for (var i = 0; i < 80; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 25)),
    );
    await tester.pump();
    final source = tester.widget<Text>(find.byKey(codeFinder).first);
    if ((source.textSpan! as TextSpan).children!.length > 1) return;
  }
  fail('Syntax colours did not arrive');
}

Future<void> showCode(
  WidgetTester tester, {
  String code = sample,
  String? html,
  String? language = 'dart',
  double width = 600,
  double scale = 1,
}) => tester.pumpWidget(
  BloatApplication(
    home: CupertinoPageScaffold(
      child: Center(
        child: MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(scale)),
          child: SizedBox(
            width: width,
            child: BloatSelectionArea(
              child: html == null
                  ? MessageCodeBlock(
                      code: code,
                      language: language,
                      style: const TextStyle(fontSize: 14),
                    )
                  : MessageText(
                      body: 'fallback',
                      formattedBody: html,
                      style: const TextStyle(fontSize: 14),
                    ),
            ),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  for (final (language, code) in [
    ('dart', sample),
    ('rust', 'fn main() { println!("Hello"); }'),
    ('json', '{"ready": true, "count": 42}'),
    ('python', 'def greet(name):\n    print("hello", name)'),
    ('auto', '{"ready": true, "count": 42}'),
  ]) {
    test(
      '$language highlighting preserves source and produces syntax tokens',
      () async {
        final job = CodeHighlightJob(code, language);
        addTearDown(job.cancel);
        final result = await job.result;
        expect(result, isNotNull);
        expect(result!.tokens.map((t) => t.text).join(), code);
        expect(
          result.tokens.map((t) => t.scope).whereType<String>().toSet().length,
          greaterThan(1),
        );
      },
    );
  }

  for (final (language, code, expected)
      in <(String, String, Map<String, String>)>[
        (
          'dart',
          'Future<void> greet(String name) async { final message = name; await room.send(message); print(room.name); return true; }',
          {
            'Future': 'type',
            'String': 'type',
            'greet': 'title.function.invoke',
            'message': 'variable',
            'send': 'title.function.invoke',
            'true': 'literal',
          },
        ),
        (
          'javascript',
          'const payload = {name: user.name, count: 42, ready: true}; client.send(payload);',
          {
            'payload': 'variable',
            'name': 'property',
            'send': 'title.function',
            '42': 'number',
            'true': 'literal',
          },
        ),
        (
          'rust',
          'fn greet(name: &str) { let message = name; room.send(message); println!("Hi"); }',
          {
            'greet': 'title.function',
            'message': 'variable',
            'send': 'title.function.invoke',
          },
        ),
      ]) {
    test('$language distinguishes names, calls and values', () async {
      final job = CodeHighlightJob(code, language);
      addTearDown(job.cancel);
      final result = (await job.result)!;
      expect(result.tokens.map((token) => token.text).join(), code);
      for (final entry in expected.entries) {
        expect(
          result.tokens
              .where((token) => token.text == entry.key)
              .map((token) => token.scope),
          contains(entry.value),
          reason: '${entry.key} in $language',
        );
      }
      expect(
        result.tokens
            .map((token) => token.scope)
            .whereType<String>()
            .toSet()
            .length,
        greaterThanOrEqualTo(5),
      );
    });
  }

  test('identifier details never recolour comments, strings or regular expressions', () async {
    for (final (language, code) in [
      (
        'dart',
        '// Widget.call(name) = true\nfinal text = "Widget.call(name) = true";',
      ),
      (
        'javascript',
        '/* Widget.call(name) = true */ const text = "Widget.call(name) = true"; const pattern = /Widget.call(name)/g;',
      ),
      (
        'rust',
        '// Widget.call(name) = true\nlet text = r#"Widget.call(name) = true"#;',
      ),
    ]) {
      final job = CodeHighlightJob(code, language);
      final result = (await job.result)!;
      job.cancel();
      expect(result.tokens.map((token) => token.text).join(), code);
      for (final token in result.tokens.where(
        (token) => token.text.contains('Widget'),
      )) {
        expect(
          {'comment', 'string', 'regexp'},
          contains(token.scope),
          reason: '$language: $token',
        );
      }
      expect(result.tokens.where((token) => token.text == 'call'), isEmpty);
    }
  });

  test(
    'syntax enrichment preserves non-ASCII identifiers and interpolation',
    () async {
      const code = 'final café = "Hello, \$name!"; final résumé = café;';
      final job = CodeHighlightJob(code, 'dart');
      addTearDown(job.cancel);
      final result = (await job.result)!;
      expect(result.tokens.map((token) => token.text).join(), code);
      expect(
        result.tokens
            .where((token) => token.text == 'café')
            .map((token) => token.scope),
        everyElement('variable'),
      );
      expect(
        result.tokens.any(
          (token) => token.scope == 'subst' && token.text.contains('name'),
        ),
        isTrue,
      );
    },
  );

  test(
    'aliases, unknown languages, large blocks and cancellation are safe',
    () async {
      expect(codeLanguage('JS'), 'javascript');
      expect(codeLanguage('rs'), 'rust');
      expect(codeLanguage('html'), 'xml');
      expect(codeLanguage('execute-this'), 'plaintext');
      expect(await CodeHighlightJob('x' * 16001, 'dart').result, isNull);
      expect(await CodeHighlightJob(sample, 'plaintext').result, isNull);
      final jobs = [
        for (var i = 0; i < 8; i++) CodeHighlightJob(sample, 'dart'),
      ];
      for (final job in jobs) {
        job.cancel();
      }
      expect(
        await Future.wait(jobs.map((j) => j.result)),
        everyElement(isNull),
      );
      final next = CodeHighlightJob(sample, 'dart');
      expect(await next.result, isNotNull);
      next.cancel();
    },
  );

  String? copied;
  setUp(() {
    copied = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
          }
          return null;
        });
  });
  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null),
  );

  Future<void> copySelection(WidgetTester tester) async {
    final region = tester.state<SelectableRegionState>(
      find.byType(SelectableRegion),
    );
    region.contextMenuButtonItems
        .singleWhere((b) => b.type == ContextMenuButtonType.copy)
        .onPressed!();
    await tester.pump();
  }

  testWidgets('copy and select-all exclude line numbers and header', (
    tester,
  ) async {
    await showCode(tester);
    expect(find.text('1\n2\n3\n4\n5'), findsOneWidget);
    await tester.tap(find.text('Copy'));
    await tester.pump();
    expect(copied, sample);
    expect(find.text('Copied'), findsOneWidget);
    copied = null;
    tester
        .state<SelectableRegionState>(find.byType(SelectableRegion))
        .selectAll(SelectionChangedCause.keyboard);
    await tester.pump();
    await copySelection(tester);
    expect(copied, sample);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'drag selection copies indentation and blank lines without gutter',
    (tester) async {
      await showCode(tester);
      await tester.pumpAndSettle();
      final target = find.descendant(
        of: find.byKey(codeFinder),
        matching: find.byType(RichText),
      );
      final paragraph = tester.renderObject<RenderParagraph>(target);
      final origin = tester.getTopLeft(target);
      final start =
          origin +
          paragraph.getOffsetForCaret(
            const TextPosition(offset: 0),
            Rect.zero,
          ) +
          const Offset(0, 8);
      final end =
          origin +
          paragraph.getOffsetForCaret(
            TextPosition(offset: sample.length),
            Rect.zero,
          ) +
          const Offset(4, 8);
      final gesture = await tester.startGesture(
        start,
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveTo(end);
      await gesture.up();
      await tester.pump();
      await copySelection(tester);
      expect(copied, sample);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('IRC copy keeps prose and multiple code blocks in message order', (
    tester,
  ) async {
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: BloatSelectionArea(
            child: TimelineSelection(
              messageIds: const ['first', 'second'],
              child: Column(
                children: [
                  TimelineSelectionRow(
                    messageId: 'first',
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('12:34 Alice '),
                        const SizedBox(width: 8),
                        Expanded(
                          child: MessageText(
                            body: 'fallback',
                            formattedBody:
                                '<p>Before</p><pre><code class="language-dart">$sample\n</code></pre><p>Between</p><pre><code>last()</code></pre><p>After</p>',
                            style: const TextStyle(fontSize: 14),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const TimelineSelectionRow(
                    messageId: 'second',
                    child: Text('12:35 Bob Next message'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    tester
        .state<SelectableRegionState>(find.byType(SelectableRegion))
        .selectAll(SelectionChangedCause.keyboard);
    await tester.pump();
    await copySelection(tester);
    expect(copied, contains('Before\n$sample\nBetween\nlast()\nAfter'));
    expect(copied!.indexOf('Alice'), lessThan(copied!.indexOf('Before')));
    expect(copied!.indexOf('After'), lessThan(copied!.indexOf('Bob')));
    expect(copied, isNot(contains('Copy')));
    expect(copied, isNot(contains('1\n2')));
    expect(copied, isNot(contains('\uFFFC')));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'IRC copy keeps inline code and mentions in reading order on one line',
    (tester) async {
      Future<void> show(String html) => tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: BloatSelectionArea(
              child: TimelineSelection(
                messageIds: const ['first', 'second'],
                child: Column(
                  children: [
                    TimelineSelectionRow(
                      messageId: 'first',
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('12:34 Alice '),
                          const SizedBox(width: 8),
                          Expanded(
                            child: MessageText(
                              body: 'fallback',
                              formattedBody: html,
                              style: const TextStyle(fontSize: 14),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const TimelineSelectionRow(
                      messageId: 'second',
                      child: Text('12:35 Bob Next message'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      final words = List.filled(30, 'word').join(' ');
      for (final (html, expected) in [
        (
          '<p>Run <code>flutter test</code> then check <code>dnix.lock</code> '
              'and ask <a href="https://matrix.to/#/@ada:remote.test">Ada</a>.</p>',
          // Without the room's members, a mention shows the ID it links.
          'Run flutter test then check dnix.lock and ask @ada:remote.test.',
        ),
        // Code on a wrapped line still follows the text before it.
        ('<p>$words <code>chip</code> end</p>', '$words chip end'),
        // A list copies directly under the line before it.
        (
          '<p>Checklist:</p>\n<ul>\n<li>run <code>x</code></li>\n'
              '<li>check</li>\n</ul>',
          'Checklist:\n• run x\n• check',
        ),
        // The room before a nested item is not text, and a marker runs on
        // into its item's text.
        (
          '<ol><li>Second<ul><li>Nested<br>more</li></ul></li></ol>',
          '1. Second\n• Nested\nmore',
        ),
        // A paragraph after a list keeps its blank line.
        (
          '<ul><li>one</li><li>two</li></ul><p>after</p>',
          '• one\n• two\n\nafter',
        ),
        // Code that wraps copies as one command, without padding.
        (
          '<p>Then run <code>$longCommand</code> to confirm.</p>',
          'Then run $longCommand to confirm.',
        ),
        (
          '<p><code>git push origin HEAD:master</code></p>',
          'git push origin HEAD:master',
        ),
        // Paragraphs and code blocks still start on lines of their own.
        (
          '<p>Run <code>x</code> now</p><pre><code>block()</code></pre>'
              '<p>After <code>y</code>.</p>',
          'Run x now\nblock()\nAfter y.',
        ),
      ]) {
        await show(html);
        await tester.pumpAndSettle();
        tester
            .state<SelectableRegionState>(find.byType(SelectableRegion))
            .selectAll(SelectionChangedCause.keyboard);
        await tester.pump();
        copied = null;
        await copySelection(tester);
        expect(copied, contains(expected));
        expect(copied!.indexOf('Alice'), lessThan(copied!.indexOf(expected)));
        expect(copied!.indexOf(expected), lessThan(copied!.indexOf('Bob')));
        expect(copied, isNot(contains('\uFFFC')));
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );

  testWidgets(
    'inline code is text in the platform code font with a box on each line',
    (tester) async {
      const message = ValueKey('message');
      Future<void> show(
        String html, {
        BloatPalette palette = BloatPalette.dark,
      }) async {
        await tester.pumpWidget(
          BloatApplication(
            theme: bloatTheme(
              Brightness.dark,
              glass: bloatGlassTheme(AppearancePreferences(palette: palette)),
            ),
            home: CupertinoPageScaffold(
              child: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 500,
                  child: MessageText(
                    key: message,
                    body: 'fallback',
                    formattedBody: html,
                    style: const TextStyle(fontSize: 14, height: 1.5),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      RenderParagraph paragraph() => tester.renderObject<RenderParagraph>(
        find
            .descendant(
              of: find.byKey(message),
              matching: find.byType(RichText),
            )
            .first,
      );
      RenderInlineCodeBoxes boxes() => tester.renderObject(
        find.descendant(
          of: find.byKey(message),
          matching: find.byType(InlineCodeBoxes),
        ),
      );
      Rect glyphs(String text) {
        final start = paragraph().text.toPlainText().indexOf(text);
        expect(start, isNonNegative);
        return paragraph()
            .getBoxesForSelection(
              TextSelection(baseOffset: start, extentOffset: start + 1),
            )
            .single
            .toRect();
      }

      // The character a fragment's padded edge covers.
      String edge(InlineCodeFragment fragment, {required bool right}) {
        final x = right
            ? fragment.rect.right - inlineCodePadding - 1
            : fragment.rect.left + inlineCodePadding + 1;
        final position = paragraph().getPositionForOffset(
          Offset(x, fragment.rect.center.dy),
        );
        final text = paragraph().text.toPlainText();
        final at = right ? position.offset - 1 : position.offset;
        return text[at.clamp(0, text.length - 1)];
      }

      await show('<p>Run flutter test now</p>');
      final plainHeight = tester.getSize(find.byKey(message)).height;
      final plainSpace = glyphs(' ').width;
      expect(find.byType(InlineCodeBoxes), findsNothing);

      await show('<p>Run <code>flutter test</code> now</p>');
      final code = paragraph().text.toPlainText();
      // The spaces beside the code make room for the padding, so the text
      // and copies are unchanged and nothing splits the paragraph.
      expect(code, 'Run flutter test now');
      expect(paragraph().childCount, 0);
      final span = (paragraph().text as TextSpan).children!
          .whereType<TextSpan>()
          .expand((span) => span.children ?? const <InlineSpan>[])
          .whereType<InlineCodeSpan>()
          .single;
      final inner = span.children!.single as TextSpan;
      expect(inner.text, 'flutter test');
      expect(inner.style!.fontFamily, switch (defaultTargetPlatform) {
        TargetPlatform.windows => 'Consolas',
        TargetPlatform.macOS => 'Menlo',
        _ => 'DejaVu Sans Mono',
      });
      expect(inner.style!.fontSize, moreOrLessEquals(14 * inlineCodeScale));
      // The box fits inside the line rather than making it taller.
      expect(
        tester.getSize(find.byKey(message)).height,
        moreOrLessEquals(plainHeight),
      );
      var fragments = boxes().fragments();
      expect(fragments, hasLength(1));
      final short = fragments.single;
      expect(short.closedLeft && short.closedRight, isTrue);
      final first = glyphs('f'), last = glyphs('t ');
      expect(short.rect.left, moreOrLessEquals(first.left - inlineCodePadding));
      expect(
        short.rect.right,
        moreOrLessEquals(last.right + inlineCodePadding),
      );
      // The padding sits in the room added after "Run ", not over its space.
      final space = glyphs(' ');
      expect(space.width, moreOrLessEquals(plainSpace + inlineCodePadding));
      expect(short.rect.left, moreOrLessEquals(space.left + plainSpace));
      // Code against punctuation has no space to widen, so it keeps room
      // that copies as nothing.
      await show('<p>Run (<code>flutter</code>) now</p>');
      expect(paragraph().text.toPlainText(), 'Run (￼flutter￼) now');
      final tight = boxes().fragments().single;
      expect(tight.rect.left, moreOrLessEquals(glyphs('(').right));
      await show('<p>Run <code>flutter test</code> now</p>');
      expect(short.rect.top, greaterThanOrEqualTo(0));
      expect(short.rect.bottom, lessThanOrEqualTo(plainHeight));
      final colors = BloatTheme.of(tester.element(find.byKey(message))).colors;
      expect(boxes().fill, colors.text.withValues(alpha: .06));
      expect(boxes().border, colors.border);
      expect(
        boxes(),
        paints
          ..rrect(color: boxes().fill)
          ..path(color: boxes().border),
      );
      await show(
        '<p>Run <code>flutter test</code> now</p>',
        palette: BloatPalette.light,
      );
      final light = BloatTheme.of(tester.element(find.byKey(message))).colors;
      expect(light.text, isNot(colors.text));
      expect(boxes().fill, light.text.withValues(alpha: .06));
      expect(boxes().border, light.border);

      // Code that wraps has a box on each line, rounded only where the code
      // starts and ends and open where it continues. These words break only
      // at spaces, which stay at the end of a line.
      final spaced = List.filled(16, 'flutter').join(' ');
      await show('<p>Then run <code>$spaced</code> to confirm.</p>');
      fragments = boxes().fragments();
      expect(fragments.length, greaterThanOrEqualTo(3));
      expect(fragments.first.closedLeft, isTrue);
      expect(fragments.first.closedRight, isFalse);
      for (final middle in fragments.skip(1).take(fragments.length - 2)) {
        expect(middle.closedLeft || middle.closedRight, isFalse);
      }
      expect(fragments.last.closedLeft, isFalse);
      expect(fragments.last.closedRight, isTrue);
      for (final (index, fragment) in fragments.indexed) {
        // No box keeps the space where its line wrapped.
        expect(edge(fragment, right: false), isNot(' '));
        expect(edge(fragment, right: true), isNot(' '));
        if (index > 0) {
          // Continued lines line up with the text, and boxes stay apart.
          expect(fragment.rect.left, moreOrLessEquals(-inlineCodePadding));
          expect(
            fragment.rect.top,
            greaterThan(fragments[index - 1].rect.bottom),
          );
        }
      }

      // Code that starts the message lines up with the text on every line.
      await show('<p><code>$longCommand</code></p>');
      expect(paragraph().text.toPlainText(), longCommand);
      fragments = boxes().fragments();
      expect(fragments.length, greaterThanOrEqualTo(2));
      for (final fragment in fragments) {
        expect(fragment.rect.left, moreOrLessEquals(-inlineCodePadding));
      }

      // Code that starts a line after a break lines up with the line above,
      // including the newline Markdown writes after <br />.
      for (final br in ['<br />', '<br />\n']) {
        await show('<p>Run this:$br<code>flutter test</code></p>');
        expect(
          boxes().fragments().single.rect.left,
          moreOrLessEquals(-inlineCodePadding),
          reason: br.replaceAll("\n", r"\n"),
        );
      }

      // Markup inside code keeps its style in one box; blank code gets none.
      await show('<p>Run <code>a<b>b</b></code> and <code> </code> now</p>');
      final marked = (paragraph().text as TextSpan).children!
          .whereType<TextSpan>()
          .expand((span) => span.children ?? const <InlineSpan>[])
          .whereType<InlineCodeSpan>()
          .single;
      expect(marked.toPlainText(), 'ab');
      expect(
        (marked.children!.last as TextSpan).style!.fontWeight,
        FontWeight.w600,
      );
      expect(boxes().fragments(), hasLength(1));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.macOS,
      TargetPlatform.linux,
    }),
  );

  testWidgets(
    'long lines scroll horizontally without overflowing at large text',
    (tester) async {
      await showCode(
        tester,
        code: 'final longLine = "${'x' * 120}";\nnext();',
        width: 250,
        scale: 2,
      );
      final scroll = tester.widget<SingleChildScrollView>(
        find.descendant(
          of: find.byType(MessageCodeBlock),
          matching: find.byType(SingleChildScrollView),
        ),
      );
      expect(scroll.scrollDirection, Axis.horizontal);
      expect(scroll.controller!.position.maxScrollExtent, greaterThan(100));
      expect(tester.takeException(), isNull);
      final gutter = tester.renderObject<RenderParagraph>(
        find.byKey(const ValueKey('code-line-numbers')),
      );
      final source = tester.renderObject<RenderParagraph>(
        find.descendant(
          of: find.byKey(codeFinder),
          matching: find.byType(RichText),
        ),
      );
      expect(gutter.size.height, closeTo(source.size.height, .01));
      scroll.controller!.jumpTo(100);
      await tester.pump();
      expect(scroll.controller!.offset, 100);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('code markup cannot execute links or reveal hidden spoilers', (
    tester,
  ) async {
    await showCode(
      tester,
      html: '<span data-mx-spoiler="secret"><pre><code class="language-dart">hidden()</code></pre></span><pre><code class="language-nonsense">&lt;script&gt;literal&lt;/script&gt;<object>DROP</object><a href="https://test.invalid">link text</a></code></pre>',
    );
    expect(find.byType(MessageCodeBlock), findsOneWidget);
    final block = tester.widget<MessageCodeBlock>(
      find.byType(MessageCodeBlock),
    );
    expect(block.code, '<script>literal</script>link text');
    expect(find.textContaining('hidden()'), findsNothing);
    await tester.tap(find.text('[Spoiler: secret — reveal]'));
    await tester.pump();
    expect(find.byType(MessageCodeBlock), findsNWidgets(2));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('editing a message updates copied source and line count', (
    tester,
  ) async {
    await showCode(tester);
    await showCode(tester, code: 'new source', language: 'plaintext');
    expect(find.text('1'), findsOneWidget);
    await tester.tap(find.text('Copy'));
    await tester.pump();
    expect(copied, 'new source');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'language picker changes presentation without changing copied code',
    (tester) async {
      await showCode(tester, language: 'unknown-language');
      expect(find.text('Plain text'), findsOneWidget);
      await tester.tap(find.text('Plain text'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Dart'));
      await tester.pumpAndSettle();
      await waitForHighlight(tester);
      expect(find.text('Dart'), findsOneWidget);
      await tester.tap(find.text('Copy'));
      await tester.pump();
      expect(copied, sample);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('clipboard failure reports an error without claiming success', (
    tester,
  ) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          throw PlatformException(code: 'unavailable');
        }
        return null;
      },
    );
    await showCode(tester);
    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();
    expect(find.text('Could not copy code. Please try again.'), findsOneWidget);
    expect(find.text('Copied'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('syntax colours arrive without changing an active selection', (
    tester,
  ) async {
    await showCode(tester);
    await tester.pump();
    tester
        .state<SelectableRegionState>(find.byType(SelectableRegion))
        .selectAll(SelectionChangedCause.keyboard);
    await waitForHighlight(tester);
    await copySelection(tester);
    expect(copied, sample);
    final source = tester.widget<Text>(find.byKey(codeFinder));
    final colors = (source.textSpan! as TextSpan).children!
        .cast<TextSpan>()
        .map((s) => s.style!.color)
        .toSet();
    expect(colors.length, greaterThan(2));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('many tiny fences have bounded panels without losing text', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 2000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await showCode(
      tester,
      html: [
        for (var i = 0; i < 20; i++)
          '<pre><code class="language-text">fence-$i</code></pre>',
      ].join(),
    );
    await tester.pumpAndSettle();
    expect(find.byType(MessageCodeBlock), findsNWidgets(8));
    tester
        .state<SelectableRegionState>(find.byType(SelectableRegion))
        .selectAll(SelectionChangedCause.keyboard);
    await tester.pump();
    await copySelection(tester);
    for (var i = 0; i < 20; i++) {
      expect(copied, contains('fence-$i'));
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final brightness in Brightness.values) {
    testWidgets('One Dark Vivid colours are retained in $brightness', (
      tester,
    ) async {
      const code =
          '// Greeting\nFuture<void> greet(String name) async {\n  final message = "Hello";\n  final count = 42;\n  await room.send(message, ready: true);\n  print(room.name);\n}';
      await tester.pumpWidget(
        BloatApplication(
          theme: bloatTheme(brightness),
          home: CupertinoPageScaffold(
            child: Center(
              child: SizedBox(
                width: 700,
                child: MessageCodeBlock(
                  code: code,
                  language: 'dart',
                  style: const TextStyle(fontSize: 14),
                ),
              ),
            ),
          ),
        ),
      );
      await waitForHighlight(tester);
      final source = tester.widget<Text>(find.byKey(codeFinder));
      final spans = (source.textSpan! as TextSpan).children!.cast<TextSpan>();
      // The requested upstream palette deliberately mutes comments and reuses
      // colours for related roles; don't invent extra colours to hit a count.
      for (final entry in <String, Color>{
        '// Greeting': const Color(0xff5c6370),
        'Future': const Color(0xffe5c07b),
        'String': const Color(0xffe5c07b),
        'greet': const Color(0xff61afef),
        'final': const Color(0xffd55fde),
        'true': const Color(0xffd55fde),
        'message': const Color(0xffbbbbbb),
        '"Hello"': const Color(0xff89ca78),
        '42': const Color(0xffd19a66),
        'send': const Color(0xff61afef),
        'ready': const Color(0xffef596f),
      }.entries) {
        expect(
          spans
              .where((span) => span.text == entry.key)
              .map((span) => span.style!.color),
          isNotEmpty,
          reason: entry.key,
        );
        expect(
          spans
              .where((span) => span.text == entry.key)
              .map((span) => span.style!.color),
          everyElement(entry.value),
          reason: entry.key,
        );
      }
      expect(source.style!.color, const Color(0xffbbbbbb));
      final surfaces = tester.widgetList<DecoratedBox>(
        find.ancestor(
          of: find.byKey(codeFinder),
          matching: find.byType(DecoratedBox),
        ),
      );
      expect(
        surfaces.map((box) => (box.decoration as BoxDecoration).color),
        contains(const Color(0xff282c34)),
      );
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
      'JSON uses One Dark Vivid key and value colours in $brightness',
      (tester) async {
        await tester.pumpWidget(
          BloatApplication(
            theme: bloatTheme(brightness),
            home: CupertinoPageScaffold(
              child: Center(
                child: SizedBox(
                  width: 600,
                  child: const MessageCodeBlock(
                    code: '{"name": "Bloat", "count": 42, "ready": true}',
                    language: 'json',
                    style: TextStyle(fontSize: 14),
                  ),
                ),
              ),
            ),
          ),
        );
        await waitForHighlight(tester);
        final source = tester.widget<Text>(find.byKey(codeFinder));
        final spans = (source.textSpan! as TextSpan).children!.cast<TextSpan>();
        Color colorOf(String text) =>
            spans.firstWhere((span) => span.text == text).style!.color!;
        expect(colorOf('"name"'), const Color(0xffef596f));
        expect(colorOf('"Bloat"'), const Color(0xff89ca78));
        expect(colorOf('42'), const Color(0xffd19a66));
        expect(colorOf('true'), const Color(0xffd19a66));
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  for (final palette in BloatPalette.values) {
    testWidgets('readable code panel in ${palette.name}', (tester) async {
      const capture = bool.fromEnvironment('BLOAT_CAPTURE_CODE');
      final key = GlobalKey();
      if (capture) {
        await tester.runAsync(() async {
          for (final entry in {
            '.AppleSystemUIFont': '/System/Library/Fonts/SFNS.ttf',
            'Menlo': '/System/Library/Fonts/Menlo.ttc',
            'DejaVu Sans Mono': '/System/Library/Fonts/Menlo.ttc',
          }.entries) {
            final file = File(entry.value);
            if (file.existsSync()) {
              await (FontLoader(entry.key)..addFont(
                    Future.value(ByteData.sublistView(file.readAsBytesSync())),
                  ))
                  .load();
            }
          }
          await (FontLoader('packages/cupertino_icons/CupertinoIcons')..addFont(
                rootBundle.load(
                  'packages/cupertino_icons/assets/CupertinoIcons.ttf',
                ),
              ))
              .load();
        });
      }
      final preferences = AppearancePreferences(palette: palette);
      await tester.pumpWidget(
        BloatApplication(
          theme: BloatThemeData(
            glass: bloatGlassTheme(preferences),
            preferences: preferences,
          ),
          home: RepaintBoundary(
            key: key,
            child: CupertinoPageScaffold(
              child: Center(
                child: SizedBox(
                  width: 660,
                  child: BloatSelectionArea(
                    child: MessageText(
                      body: '',
                      formattedBody: '<p>Here is the example with readable code and a separate line gutter:</p><pre><code class="language-dart">// Send a friendly greeting.\nFuture&lt;void&gt; greet(String name) async {\n  final message = "Hello, \$name!";\n\n  await room.send(message);\n  print(message);\n}</code></pre><p>Indentation and blank lines are preserved when you copy.</p>',
                      style: const TextStyle(fontSize: 14),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await waitForHighlight(tester);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      if (capture) {
        final boundary =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        await tester.runAsync(() async {
          final output = Directory('../../.tools/code-previews')
            ..createSync(recursive: true);
          final image = await boundary.toImage(pixelRatio: 2);
          try {
            final bytes = (await image.toByteData(
              format: ui.ImageByteFormat.png,
            ))!;
            await File('${output.path}/${palette.name}.png')
                .writeAsBytes(bytes.buffer.asUint8List());
          } finally {
            image.dispose();
          }
        });
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
