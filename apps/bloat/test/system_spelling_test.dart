import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/system_spelling.dart';
import 'package:desktop_services/desktop_services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _channel = MethodChannel('dev.slopbot.desktop_services/methods');

/// Stands in for the macOS spell checker: [misspelled] words are reported,
/// learned and ignored words stop being reported.
class _Checker {
  _Checker(this.misspelled, this.guesses);
  final Set<String> misspelled;
  final Map<String, List<String>> guesses;
  final calls = <MethodCall>[];

  Future<Object?> handle(MethodCall call) async {
    calls.add(call);
    final args = call.arguments as Map;
    switch (call.method) {
      case 'spelling.check':
        return [
          for (final word in RegExp(r'\w+').allMatches(args['text'] as String))
            if (misspelled.contains(word[0])) ...[word.start, word.end],
        ];
      case 'spelling.guesses':
        final text = args['text'] as String;
        return guesses[text.substring(
          args['start'] as int,
          args['end'] as int,
        )];
      case 'spelling.learn' || 'spelling.ignore':
        misspelled.remove(args['word']);
    }
    return null;
  }

  List<String> get methods => [for (final call in calls) call.method];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('Markdown code is not spell checked', () {
    List<String> code(String text) => [
      for (final range in markdownCodeRanges(text)) range.textInside(text),
    ];

    test('inline spans close on a run of the same length', () {
      expect(code('a `codde` b'), ['`codde`']);
      expect(code('a ``b ` c`` d'), ['``b ` c``']);
      expect(code('a `b c'), isEmpty);
      expect(code('``` not `fence`'), ['`fence`']);
    });

    test('fenced blocks run to their closing fence or the end', () {
      expect(code('```\ncode\n```\nafter `x`'), ['```\ncode\n```', '`x`']);
      expect(code('~~~\nstill typing'), ['~~~\nstill typing']);
      expect(code('```dart\nfinal x = foo();'), ['```dart\nfinal x = foo();']);
      // A shorter fence, or one followed by text, does not close the block.
      expect(code('````\na\n```\nb'), ['````\na\n```\nb']);
      expect(code('```\na\n```x\n```'), ['```\na\n```x\n```']);
      // Four spaces of indentation is not a fence.
      expect(code('    ```\nb'), isEmpty);
    });
  });

  group('the macOS spell check service', () {
    late _Checker checker;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      checker = _Checker({'Ths', 'tset', 'codde'}, {});
      messenger.setMockMethodCallHandler(_channel, checker.handle);
    });
    tearDown(() {
      messenger.setMockMethodCallHandler(_channel, null);
      debugDefaultTargetPlatformOverride = null;
    });
    const english = Locale('en');

    test('skips code and keeps only the newest check', () async {
      final pending = <Completer<Object?>>[];
      messenger.setMockMethodCallHandler(_channel, (call) {
        checker.calls.add(call);
        return (pending..add(Completer())).last.future;
      });
      final service = SystemSpellCheckService();
      final older = service.fetchSpellCheckSuggestions(english, 'Ths');
      final newer = service.fetchSpellCheckSuggestions(english, 'Ths `codde`');
      await pumpEventQueue();
      pending[1].complete([0, 3, 5, 10]);
      pending[0].complete([0, 3]);
      expect((await newer)!.map((span) => span.range), const [
        TextRange(start: 0, end: 3),
      ]);
      expect(await older, isNull);
    });

    test('without a native checker the field goes unchecked', () async {
      messenger.setMockMethodCallHandler(_channel, (call) async {
        checker.calls.add(call);
        throw MissingPluginException();
      });
      final service = SystemSpellCheckService();
      expect(await service.fetchSpellCheckSuggestions(english, 'Ths'), isNull);
      expect(await service.fetchSpellCheckSuggestions(english, 'tset'), isNull);
      expect(checker.calls, hasLength(1));
    });

    test('a failing checker is reported, not hidden', () async {
      messenger.setMockMethodCallHandler(
        _channel,
        (call) async => throw PlatformException(code: 'failed'),
      );
      await expectLater(
        SystemSpellCheckService().fetchSpellCheckSuggestions(english, 'Ths'),
        throwsA(isA<DesktopException>()),
      );
    });
  });

  group('the composer field on macOS', () {
    late _Checker checker;
    late TextEditingController controller;
    final field = find.byType(EditableText);

    Future<void> show(WidgetTester tester) async {
      checker = _Checker(
        {'Ths', 'tset', 'codde'},
        {
          'tset': ['test', 'set', 'stet'],
          'Ths': ['This', 'The'],
        },
      );
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        _channel,
        checker.handle,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          _channel,
          null,
        ),
      );
      controller = TextEditingController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: Center(
              child: SizedBox(
                width: 500,
                child: BloatTextField(
                  controller: controller,
                  spellCheck: true,
                  maxLines: 3,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.enterText(field, 'Ths is a tset of `codde`');
      await tester.pumpAndSettle();
    }

    List<String> underlined(WidgetTester tester) {
      final words = <String>[];
      tester.state<EditableTextState>(field).renderEditable.text!.visitChildren(
        (span) {
          if (span is TextSpan &&
              span.style?.decoration == TextDecoration.underline &&
              span.style?.decorationStyle == TextDecorationStyle.dotted) {
            words.add(span.text!);
          }
          return true;
        },
      );
      return words;
    }

    // The checker's current results. Unlike the underline, which Flutter
    // leaves off the word at the cursor, they include a right-clicked word.
    List<String> misspelled(WidgetTester tester) {
      final results = tester.state<EditableTextState>(field).spellCheckResults!;
      return [
        for (final span in results.suggestionSpans)
          span.range.textInside(results.spellCheckedText),
      ];
    }

    Future<void> rightClick(WidgetTester tester, int offset) async {
      final editable = tester.state<EditableTextState>(field).renderEditable;
      final box = editable
          .getBoxesForSelection(
            TextSelection(baseOffset: offset, extentOffset: offset + 1),
          )
          .first;
      await tester.tapAt(
        editable.localToGlobal(box.toRect().center),
        buttons: kSecondaryMouseButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
    }

    testWidgets('misspellings are underlined and a right click corrects them', (
      tester,
    ) async {
      await show(tester);
      expect(underlined(tester), ['Ths', 'tset']);
      await rightClick(tester, 10);
      expect(
        controller.selection,
        const TextSelection(baseOffset: 9, extentOffset: 13),
      );
      // Corrections lead the menu, then the dictionary, then editing.
      final order = [
        'test',
        'set',
        'stet',
        'Ignore Spelling',
        'Learn Spelling',
        'Copy',
      ];
      final tops = [
        for (final label in order) tester.getTopLeft(find.text(label)).dy,
      ];
      expect(tops, orderedEquals([...tops]..sort()));
      expect(checker.calls.last.arguments, {
        'text': 'Ths is a tset of `codde`',
        'start': 9,
        'end': 13,
      });
      await tester.tap(find.text('test'));
      await tester.pumpAndSettle();
      expect(controller.text, 'Ths is a test of `codde`');
      expect(controller.selection, const TextSelection.collapsed(offset: 13));
      expect(find.text('Ignore Spelling'), findsNothing);
      expect(underlined(tester), ['Ths']);
      expect(tester.takeException(), isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('learning or ignoring a word removes its underline', (
      tester,
    ) async {
      await show(tester);
      await rightClick(tester, 1);
      await tester.tap(find.text('Learn Spelling'));
      await tester.pumpAndSettle();
      expect(
        checker.calls
            .where((c) => c.method == 'spelling.learn')
            .single
            .arguments,
        {'word': 'Ths'},
      );
      expect(misspelled(tester), ['tset']);
      // Without corrections the menu still offers the dictionary.
      checker.guesses.remove('tset');
      await rightClick(tester, 10);
      expect(find.text('test'), findsNothing);
      expect(find.text('Copy'), findsOneWidget);
      await tester.tap(find.text('Ignore Spelling'));
      await tester.pumpAndSettle();
      expect(
        checker.calls
            .where((c) => c.method == 'spelling.ignore')
            .single
            .arguments,
        {'word': 'tset'},
      );
      expect(misspelled(tester), isEmpty);
      controller.selection = TextSelection.collapsed(
        offset: controller.text.length,
      );
      await tester.pump();
      expect(underlined(tester), isEmpty);
      expect(controller.text, 'Ths is a tset of `codde`');
      expect(tester.takeException(), isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('a correctly spelled word keeps the ordinary menu', (
      tester,
    ) async {
      await show(tester);
      await rightClick(tester, 5);
      expect(find.text('Copy'), findsOneWidget);
      expect(find.text('Learn Spelling'), findsNothing);
      expect(checker.methods, isNot(contains('spelling.guesses')));
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  });

  testWidgets(
    'Windows and Linux fields stay unchecked without native calls',
    (tester) async {
      final calls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        _channel,
        (call) async => calls.add(call),
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          _channel,
          null,
        ),
      );
      await tester.pumpWidget(
        const BloatApplication(home: BloatTextField(spellCheck: true)),
      );
      await tester.enterText(find.byType(EditableText), 'Ths is a tset');
      await tester.pumpAndSettle();
      expect(
        tester
            .state<EditableTextState>(find.byType(EditableText))
            .spellCheckEnabled,
        isFalse,
      );
      expect(calls, isEmpty);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.linux,
      TargetPlatform.windows,
    }),
  );
}
