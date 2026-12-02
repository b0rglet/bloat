// macOS acceptance for the system spell checker in a real, sandboxed build:
// FLUTTER_XCODE_BLOAT_MULTI_WINDOW=NO flutter test integration_test/macos_spelling_test.dart -d macos
// It ignores words for this run only and never learns one, which would change
// the user's dictionary.
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final field = find.byType(EditableText);

  List<String> underlined(WidgetTester tester) {
    final words = <String>[];
    tester.state<EditableTextState>(field).renderEditable.text!.visitChildren((
      span,
    ) {
      if (span is TextSpan &&
          span.style?.decoration == TextDecoration.underline &&
          span.style?.decorationStyle == TextDecorationStyle.dotted) {
        words.add(span.text!);
      }
      return true;
    });
    return words;
  }

  Future<void> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      await tester.pump();
    }
    expect(done(), isTrue);
  }

  Future<void> checked(WidgetTester tester, String text) => until(
    tester,
    () =>
        tester
            .state<EditableTextState>(field)
            .spellCheckResults
            ?.spellCheckedText ==
        text,
  );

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
    await until(
      tester,
      () => find.text('Ignore Spelling').evaluate().isNotEmpty,
    );
  }

  testWidgets(
    'the system spell checker underlines, corrects and ignores words',
    (tester) async {
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: Center(
              child: SizedBox(
                width: 520,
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
      // The word at the cursor is never underlined, as in AppKit.
      await tester.enterText(field, 'Ths is a tset of `codde` 👋🏽 helo there');
      await checked(tester, controller.text);
      // Code is skipped; offsets stay right after the emoji.
      expect(underlined(tester), ['Ths', 'tset', 'helo']);

      await rightClick(tester, 10);
      expect(find.text('test'), findsOneWidget);
      await tester.tap(find.text('test'));
      await checked(tester, 'Ths is a test of `codde` 👋🏽 helo there');
      expect(underlined(tester), ['Ths', 'helo']);

      // The right-clicked word is selected, so check the results themselves.
      await rightClick(tester, 1);
      await tester.tap(find.text('Ignore Spelling'));
      await until(tester, () => misspelled(tester).length == 1);
      expect(misspelled(tester), ['helo']);
    },
    skip: defaultTargetPlatform != TargetPlatform.macOS,
  );
}
