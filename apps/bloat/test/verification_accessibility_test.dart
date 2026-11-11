import 'dart:io';

import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/features/account/account_panel.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'verification_dialog_test.dart' show TestVerification, code;

Future<void> _loadLocalFonts(WidgetTester tester) async {
  // Exercise real font metrics on macOS; other hosts still run the layout and
  // scrolling assertions with Flutter's test font.
  await tester.runAsync(() async {
    final fonts = {
      '.AppleSystemUIFont': '/System/Library/Fonts/SFNS.ttf',
      '.SF UI Text': '/System/Library/Fonts/SFNS.ttf',
      'CupertinoSystemText': '/System/Library/Fonts/SFNS.ttf',
      'CupertinoSystemDisplay': '/System/Library/Fonts/SFNS.ttf',
      'Apple Color Emoji': '/System/Library/Fonts/Apple Color Emoji.ttc',
      'monospace': '/System/Library/Fonts/Menlo.ttc',
    };
    for (final entry in fonts.entries) {
      final file = File(entry.value);
      if (!file.existsSync()) continue;
      await (FontLoader(entry.key)..addFont(
            Future.value(ByteData.sublistView(file.readAsBytesSync())),
          ))
          .load();
    }
  });
}

void main() {
  for (final (size, scale, otherUser) in [
    (const Size(760, 560), 2.0, false),
    (const Size(480, 420), 1.0, false),
    (const Size(760, 560), 1.0, false),
    (const Size(760, 560), 2.0, true),
    (const Size(480, 420), 1.0, true),
  ]) {
    testWidgets(
      'verification comparison is reachable at $size/$scale/other:$otherUser',
      (tester) async {
        await _loadLocalFonts(tester);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final session = TestVerification();
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox());
          await session.updates.close();
        });
        await tester.pumpWidget(
          BloatApplication(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(scale)),
              child: child!,
            ),
            home: VerificationDialog(
              session: session,
              localAccountId: otherUser
                  ? '@local:my-account.example.org'
                  : null,
              otherUserId: otherUser
                  ? '@remote:other-person.example.org'
                  : null,
            ),
          ),
        );
        session.updates.add(code);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(session.confirmations, 0);

        final match = find.text('They match');
        final mismatch = find.text('They don’t match');
        final cancel = find.text('Cancel');
        final actionRects = [
          tester.getRect(match),
          tester.getRect(mismatch),
          tester.getRect(cancel),
        ];
        for (final action in [match, mismatch, cancel]) {
          expect(action.hitTestable(), findsOneWidget);
        }

        final scrollable = find.descendant(
          of: find.byType(VerificationDialog),
          matching: find.byType(SingleChildScrollView),
        );
        expect(scrollable, findsOneWidget);
        final viewport = tester.getRect(scrollable);
        for (final text in [...code.emoji, ...code.labels]) {
          final item = find.text(text);
          await tester.ensureVisible(item);
          await tester.pumpAndSettle();
          final bounds = tester.getRect(item);
          expect(bounds.top, greaterThanOrEqualTo(viewport.top));
          expect(bounds.bottom, lessThanOrEqualTo(viewport.bottom));
          expect(bounds.left, greaterThanOrEqualTo(viewport.left));
          expect(bounds.right, lessThanOrEqualTo(viewport.right));
        }
        final numbers = find.text('1234   5678   9012');
        await tester.ensureVisible(numbers);
        await tester.pumpAndSettle();
        final numbersRect = tester.getRect(numbers);
        expect(numbersRect.top, greaterThanOrEqualTo(viewport.top));
        expect(numbersRect.bottom, lessThanOrEqualTo(viewport.bottom));
        expect(numbersRect.left, greaterThanOrEqualTo(viewport.left));
        expect(numbersRect.right, lessThanOrEqualTo(viewport.right));
        expect(tester.getRect(match), actionRects[0]);
        expect(tester.getRect(mismatch), actionRects[1]);
        expect(tester.getRect(cancel), actionRects[2]);
        expect(tester.takeException(), isNull);
        expect(session.confirmations, 0);

        await tester.tap(match);
        await tester.pump();
        expect(session.confirmations, 1);
        expect(
          find.text(
            otherUser
                ? 'Waiting for verification to finish…'
                : 'Waiting for confirmation on your other device…',
          ),
          findsOneWidget,
        );
      },
    );
  }
}
