import 'package:bloat/app/native_widgets.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:bloat/features/timeline/message_text.dart';

void main() {
  testWidgets('Matrix link schemes require a token boundary', (tester) async {
    final rejected = <String>[
      'automatrix:config',
      for (final prefix in [
        'auto',
        '1',
        '_',
        '+',
        '-',
        '.',
        'é',
        '中',
        '\u0301',
        '١',
        '𝔘',
      ]) ...['${prefix}matrix:r/test', '${prefix}https://matrix.to/#/!r:test'],
    ];
    const matrix = 'matrix:r/example.org';
    const web = r'https://matrix.to/#/!room:example.org/$event';
    final body = '${rejected.join(' ')}\n($matrix). $web;';
    final opened = <String>[];
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: Center(
            child: SizedBox(
              width: 700,
              child: MessageText(
                body: body,
                style: const TextStyle(fontSize: 12),
                onMessageLink: opened.add,
              ),
            ),
          ),
        ),
      ),
    );
    final paragraph = _messageParagraph(tester);
    expect(paragraph.text.toPlainText(), body);
    expect(_messageLinks(paragraph).map((span) => span.text), [matrix, web]);
    for (final link in [matrix, web]) {
      final start = body.lastIndexOf(link);
      final box = paragraph
          .getBoxesForSelection(
            TextSelection(baseOffset: start, extentOffset: start + 5),
          )
          .first
          .toRect();
      await tester.tapAt(paragraph.localToGlobal(box.center));
    }
    expect(opened, [matrix, web]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('embedded candidates do not consume the Matrix link cap', (
    tester,
  ) async {
    final rejected = List.generate(40, (i) => 'automatrix:config$i');
    final valid = List.generate(40, (i) => 'matrix:r/room$i:example.org');
    final body = [...rejected, ...valid].join(' ');
    Future<void> show({required bool enabled}) => tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: MessageText(
            body: body,
            style: const TextStyle(fontSize: 10),
            onMessageLink: enabled ? (_) {} : null,
          ),
        ),
      ),
    );
    await show(enabled: true);
    expect(_messageParagraph(tester).text.toPlainText(), body);
    expect(
      _messageLinks(_messageParagraph(tester)).map((span) => span.text),
      valid.take(32),
    );
    await show(enabled: false);
    expect(_messageParagraph(tester).text.toPlainText(), body);
    expect(_messageLinks(_messageParagraph(tester)), isEmpty);
    await show(enabled: true);
    expect(
      _messageLinks(_messageParagraph(tester)).map((span) => span.text),
      valid.take(32),
    );
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });

  testWidgets('each reply groups its own message above its clickable quote', (
    tester,
  ) async {
    final jumps = <String>[];
    Widget row(String sender, String body, {ReplyPreview? reply}) => MessageRow(
      message: ChatMessage(
        id: sender,
        senderId: '@$sender:test',
        senderName: sender,
        body: body,
        timestamp: DateTime(2026),
        reply: reply,
      ),
      usernameColumnWidth: 100,
      onJumpToReply: reply == null ? null : () => jumps.add(reply.eventId),
    );
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: BloatSelectionArea(
            child: Column(
              children: [
                row('Alice', 'Previous message'),
                row(
                  'Bob',
                  'First response',
                  reply: const ReplyPreview(
                    eventId: r'$original',
                    senderId: '@alex:test',
                    senderName: 'Alex',
                    body: 'First original',
                    unavailable: false,
                  ),
                ),
                row(
                  'Charlie',
                  'Second response',
                  reply: const ReplyPreview(
                    eventId: r'$other',
                    senderId: '@maya:test',
                    senderName: 'Maya',
                    body: 'Second original',
                    unavailable: false,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    final first = tester.getRect(find.byKey(const ValueKey('reply-group-Bob')));
    final second = tester.getRect(
      find.byKey(const ValueKey('reply-group-Charlie')),
    );
    expect(
      tester.getBottomLeft(find.text('Previous message')).dy,
      lessThan(first.top),
    );
    expect(first.bottom, lessThan(second.top));
    final mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      pointer: 1,
    );
    await mouse.addPointer();
    for (final (name, group, own, original) in [
      ('Bob', first, 'First response', 'First original'),
      ('Charlie', second, 'Second response', 'Second original'),
    ]) {
      final body = tester.getRect(find.text(own));
      final quote = tester.getRect(find.text(original));
      expect(group.contains(body.center), isTrue);
      expect(group.contains(quote.center), isTrue);
      expect(body.bottom, lessThan(quote.top));
      expect(body.left, lessThan(quote.left));
      expect(tester.getCenter(find.text(name)).dy, lessThan(quote.top));
      await mouse.moveTo(body.topLeft + const Offset(3, 5));
      await tester.pump();
      expect(
        tester.binding.mouseTracker.debugDeviceActiveCursor(1),
        SystemMouseCursors.text,
      );
      await mouse.down(body.center);
      await mouse.up();
      await mouse.moveTo(quote.topLeft + const Offset(3, 5));
      await tester.pump();
      expect(
        tester.binding.mouseTracker.debugDeviceActiveCursor(1),
        SystemMouseCursors.click,
      );
      await mouse.down(quote.center);
      await mouse.up();
    }
    await mouse.removePointer();
    expect(jumps, [r'$original', r'$other']);
  });

  for (final key in [LogicalKeyboardKey.enter, LogicalKeyboardKey.space]) {
    testWidgets('quoted replies support ${key.keyLabel} from keyboard focus', (
      tester,
    ) async {
      final before = FocusNode(), after = FocusNode();
      final semantics = tester.ensureSemantics();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        before.dispose();
        after.dispose();
      });
      try {
        var jumps = 0;
        await tester.pumpWidget(
          BloatApplication(
            home: CupertinoPageScaffold(
              child: Column(
                children: [
                  CupertinoButton(
                    focusNode: before,
                    onPressed: () {},
                    child: const Text('Before'),
                  ),
                  BloatSelectionArea(
                    child: MessageRow(
                      message: _quotedMessage(),
                      usernameColumnWidth: 100,
                      onJumpToReply: () => jumps++,
                    ),
                  ),
                  CupertinoButton(
                    focusNode: after,
                    onPressed: () {},
                    child: const Text('After'),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final quote = find.byKey(const ValueKey('reply-preview-reply'));
        final bounds = tester.getRect(quote);
        before.requestFocus();
        await tester.pump();
        // Traverse the actual selectable-region and quote focus targets.
        for (var i = 0; i < 4; i++) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pumpAndSettle();
          if (FocusManager.instance.primaryFocus?.debugLabel ==
                  'Replied message' ||
              after.hasFocus) {
            break;
          }
        }
        expect(
          after.hasFocus,
          isFalse,
          reason: 'The quote must be reachable before the following control.',
        );
        expect(
          FocusManager.instance.primaryFocus?.debugLabel,
          'Replied message',
        );
        final action = find.bySemanticsLabel(RegExp('Go to replied message'));
        final data = tester.getSemantics(action).getSemanticsData();
        expect(data.flagsCollection.isButton, isTrue);
        expect(data.hasAction(SemanticsAction.tap), isTrue);
        expect(
          tester.getRect(quote),
          bounds,
          reason: 'The focus ring must not resize the quote.',
        );
        final ring = tester
            .widgetList<DecoratedBox>(
              find.ancestor(of: quote, matching: find.byType(DecoratedBox)),
            )
            .where((box) => box.position == DecorationPosition.foreground)
            .single;
        expect((ring.decoration as BoxDecoration).border, isNotNull);
        await tester.sendKeyDownEvent(key);
        await tester.sendKeyRepeatEvent(key);
        await tester.sendKeyUpEvent(key);
        expect(
          jumps,
          1,
          reason: 'Holding an activation key must not navigate repeatedly.',
        );
      } finally {
        semantics.dispose();
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  }

  testWidgets(
    'quoted-reply controls preserve selected text and do not activate on copy',
    (tester) async {
      var jumps = 0;
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: BloatSelectionArea(
              child: MessageRow(
                message: _quotedMessage(),
                usernameColumnWidth: 100,
                onJumpToReply: () => jumps++,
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
      expect(copied, contains('Original'));
      expect(copied, contains('Reply'));
      expect(jumps, 0);
    },
  );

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

RenderParagraph _messageParagraph(WidgetTester tester) => tester.renderObject(
  find.descendant(
    of: find.byType(MessageText),
    matching: find.byType(RichText),
  ),
);

List<TextSpan> _messageLinks(RenderParagraph paragraph) {
  final links = <TextSpan>[];
  paragraph.text.visitChildren((span) {
    if (span is TextSpan && span.recognizer != null) links.add(span);
    return true;
  });
  return links;
}

ChatMessage _quotedMessage() => ChatMessage(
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
);
