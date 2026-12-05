import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/features/timeline/message_text.dart';
import 'package:bloat/features/timeline/time_note.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _show(
  WidgetTester tester, {
  String body = 'plain fallback',
  String? html,
  AppearancePreferences preferences = const AppearancePreferences(),
}) => tester.pumpWidget(
  BloatApplication(
    theme: BloatThemeData(preferences: preferences),
    home: CupertinoPageScaffold(
      child: BloatSelectionArea(
        child: Center(
          child: SizedBox(
            width: 700,
            child: MessageText(
              body: body,
              formattedBody: html,
              style: const TextStyle(fontSize: 14),
              onWebLink: (_) {},
              onMessageLink: (_) {},
            ),
          ),
        ),
      ),
    ),
  ),
);

List<String> _notes(WidgetTester tester) => [
  for (final element
      in find
          .descendant(of: find.byType(TimeNote), matching: find.byType(Text))
          .evaluate())
    (element.widget as Text).data!,
];

String _drawn(WidgetTester tester) => tester
    .renderObject<RenderParagraph>(
      find
          .descendant(
            of: find.byType(MessageText),
            matching: find.byType(RichText),
          )
          .first,
    )
    .text
    .toPlainText();

final _note = RegExp(r'^ \(\d{2}:\d{2}( (next|previous) day,)? your time\)$');

void main() {
  testWidgets('a time stated with a zone gets a note after it', (tester) async {
    await _show(tester, body: 'Standup at 16:00 UTC, ok?');
    expect(_notes(tester), [matches(_note)]);
    expect(_drawn(tester), 'Standup at 16:00 UTC\uFFFC, ok?');

    await _show(tester, body: 'Standup at 16:00, or 16:00 CST');
    expect(_notes(tester), isEmpty, reason: 'No zone, or an abbreviation');
  });

  testWidgets('times in code and links get no note', (tester) async {
    await _show(
      tester,
      html:
          '<code>16:00 UTC</code>, <a href="https://example.org">16:00 UTC</a>'
          '<pre><code>at 16:00 UTC</code></pre>',
    );
    expect(_notes(tester), isEmpty);

    await _show(tester, body: 'see https://example.org/at/16:00Z');
    expect(_notes(tester), isEmpty);

    await _show(tester, html: '<p><strong>16:00 UTC</strong> sharp</p>');
    expect(_notes(tester), hasLength(1), reason: 'Formatting is not code');
  });

  testWidgets('a time element gives its note from its value', (tester) async {
    await _show(
      tester,
      html: 'Call <time datetime="2026-12-05T16:00Z">tomorrow at four</time>?',
    );
    expect(_notes(tester), hasLength(1));
    expect(_drawn(tester), startsWith('Call tomorrow at four\uFFFC?'));

    // Its text is not read again for a second note.
    await _show(
      tester,
      html:
          '<time datetime="2026-12-05T16:00-06:00">'
          'Sat 2026-12-05 16:00 UTC-06:00</time> — standup',
    );
    expect(_notes(tester), hasLength(1));

    // A value without a date, time and zone is not one instant; the text is
    // read as usual.
    await _show(tester, html: '<time datetime="2026-12-05">Dec 5</time>');
    expect(_notes(tester), isEmpty);
    await _show(tester, html: '<time>16:00 UTC</time>');
    expect(_notes(tester), hasLength(1));
  });

  testWidgets('a time element whose text states another time gets no note', (
    tester,
  ) async {
    await _show(
      tester,
      html: '<time datetime="2026-12-05T18:00Z">16:00 UTC</time>',
    );
    expect(_notes(tester), isEmpty);
    // The same instant written in another zone agrees.
    await _show(
      tester,
      html: '<time datetime="2026-12-05T18:00Z">12:00 UTC-06:00</time>',
    );
    expect(_notes(tester), hasLength(1));
  });

  testWidgets('a time element hiding a spoiler gives no note until revealed', (
    tester,
  ) async {
    await _show(
      tester,
      html:
          '<time datetime="2026-12-05T16:00Z">'
          '<span data-mx-spoiler>launch at 16:00 UTC</span></time>',
    );
    expect(_notes(tester), isEmpty);
    expect(find.textContaining('your time'), findsNothing);
    await tester.tap(find.text('[Spoiler — reveal]'));
    await tester.pump();
    expect(_notes(tester), hasLength(1));
  });

  testWidgets('the setting turns notes off and on', (tester) async {
    const off = AppearancePreferences(showLocalTimes: false);
    await _show(
      tester,
      body: '16:00 UTC',
      html: '<time datetime="2026-12-05T16:00Z">four</time> and 16:00 UTC',
      preferences: off,
    );
    expect(_notes(tester), isEmpty);
    await _show(
      tester,
      body: '16:00 UTC',
      html: '<time datetime="2026-12-05T16:00Z">four</time> and 16:00 UTC',
    );
    expect(_notes(tester), hasLength(2));
  });

  testWidgets('notes follow the 12-hour clock', (tester) async {
    await _show(
      tester,
      body: '16:00 UTC',
      preferences: const AppearancePreferences(
        clockFormat: ClockFormat.twelveHour,
      ),
    );
    expect(_notes(tester).single, matches(RegExp(r'\d:\d{2} (AM|PM)')));
  });

  testWidgets('copies leave the note out', (tester) async {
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
    await _show(tester, body: 'Standup at 16:00 UTC, ok?');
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
    expect(copied, 'Standup at 16:00 UTC, ok?');
  });

  testWidgets('tapping a note shows UTC and the offset used', (tester) async {
    await _show(tester, body: 'at 2026-12-05T16:00Z');
    await tester.tap(find.byType(TimeNote));
    await tester.pumpAndSettle();
    expect(find.text('Time'), findsOneWidget);
    final details = find.textContaining(
      'Sat 2026-12-05 16:00 UTC\nYour zone: UTC',
    );
    expect(details, findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(details, findsNothing);
  });

  testWidgets('pointing at a note shows the same details', (tester) async {
    await _show(tester, body: '16:00 UTC');
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(find.byType(TimeNote)));
    addTearDown(mouse.removePointer);
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.textContaining('16:00 UTC\nYour zone: UTC'), findsOneWidget);
  });
}
