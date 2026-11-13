import 'dart:async';

import 'package:bloat/app/native_widgets.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

void main() {
  testWidgets(
    'menu hover, arrows and typeahead share one selection',
    (tester) async {
      String? selected;
      await tester.pumpWidget(
        BloatApplication(
          home: Builder(
            builder: (context) => Center(
              child: GlassButton(
                onPressed: () => unawaited(
                  showBloatMenu<String>(
                    context: context,
                    position: const Offset(100, 100),
                    items: const [
                      BloatMenuItem(value: 'alpha', child: Text('Alpha')),
                      BloatMenuItem(
                        value: 'disabled',
                        enabled: false,
                        child: Text('Alpine'),
                      ),
                      BloatMenuItem(value: 'bravo', child: Text('Bravo')),
                      BloatMenuItem(value: 'beta', child: Text('Beta')),
                      BloatMenuItem(value: 'charlie', child: Text('Charlie')),
                    ],
                  ).then((value) => selected = value),
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(find.text('Bravo')));
      await tester.pumpAndSettle();
      bool focused(String label) => tester
          .widget<GlassButton>(
            find
                .ancestor(
                  of: find.text(label),
                  matching: find.byType(GlassButton),
                )
                .first,
          )
          .focusNode!
          .hasFocus;
      expect(focused('Bravo'), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(focused('Beta'), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA, character: 'a');
      await tester.pump();
      expect(focused('Alpha'), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyB, character: 'b');
      await tester.pump();
      expect(focused('Bravo'), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyE, character: 'e');
      await tester.pump();
      expect(focused('Beta'), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(selected, 'beta');
      await mouse.removePointer();
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );
}
