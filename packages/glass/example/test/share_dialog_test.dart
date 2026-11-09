import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';
import 'package:glass_example/showcase.dart';

Finder _tooltip(String message) => find.byWidgetPredicate(
  (widget) => widget is GlassTooltip && widget.message == message,
);

void main() {
  for (final dismissWhileCopying in [false, true]) {
    testWidgets(
      dismissWhileCopying
          ? 'closing the share panel during copying does not open another dialog'
          : 'copying the example link shows a dismissible acknowledgement',
      (tester) async {
        final clipboard = Completer<void>();
        final copied = <String>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              copied.add((call.arguments as Map)['text'] as String);
              await clipboard.future;
            }
            return null;
          },
        );
        addTearDown(() {
          if (!clipboard.isCompleted) clipboard.complete();
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          );
        });
        tester.view.physicalSize = const Size(1320, 980);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(const GlassShowcaseApp());
        await tester.pumpAndSettle();
        await tester.tap(_tooltip('Share collection'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Copy example link'));
        await tester.pump();
        expect(copied, ['https://example.invalid/field-notes']);
        expect(find.text('Example link copied'), findsNothing);

        if (dismissWhileCopying) {
          await tester.tap(_tooltip('Close panel'));
          // Complete before the closing animation disposes the panel context.
          await tester.pump();
        }
        clipboard.complete();
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('A view worth sharing.'), findsNothing);
        if (dismissWhileCopying) {
          expect(find.text('Example link copied'), findsNothing);
        } else {
          expect(find.text('Example link copied'), findsOneWidget);
          await tester.tap(find.text('Done'));
          await tester.pumpAndSettle();
          expect(find.text('Example link copied'), findsNothing);
          expect(find.text('glass'), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );
  }
}
