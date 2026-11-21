import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

import 'control_state_test.dart' show stateHost;

void main() {
  // Menu rows retain an active selection and close their owning menu on use;
  // these styles are persistent controls that can open and return from a modal.
  for (final style in GlassButtonStyle.values.where(
    (style) => style != GlassButtonStyle.menu,
  )) {
    for (final typed in [false, true]) {
      testWidgets(
        'pointer modal return stays neutral and Tab restores focus for $style (typed=$typed)',
        (tester) async {
          final original = FocusManager.instance.highlightStrategy;
          FocusManager.instance.highlightStrategy =
              FocusHighlightStrategy.alwaysTraditional;
          addTearDown(() => FocusManager.instance.highlightStrategy = original);
          final opener = FocusNode(), after = FocusNode();
          final mouse = await tester.createGesture(
            kind: PointerDeviceKind.mouse,
          );
          await mouse.addPointer(location: const Offset(1, 1));
          await tester.pumpWidget(
            stateHost(
              Builder(
                builder: (context) => Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    GlassButton(
                      key: const ValueKey('opener'),
                      focusNode: opener,
                      style: style,
                      onPressed: () => showGlassDialog<void>(
                        context: context,
                        builder: (context) => GlassButton(
                          autofocus: true,
                          onPressed: () => Navigator.pop(context),
                          child: const Text('Dismiss'),
                        ),
                      ),
                      child: const Text('Open'),
                    ),
                    GlassButton(
                      focusNode: after,
                      onPressed: () {},
                      child: const Text('After'),
                    ),
                  ],
                ),
              ),
            ),
          );
          final button = find.byKey(const ValueKey('opener'));
          bool ring() {
            if (style == GlassButtonStyle.glass) {
              return tester
                  .widget<GlassSurface>(
                    find.descendant(
                      of: button,
                      matching: find.byType(GlassSurface),
                    ),
                  )
                  .focused;
            }
            final decoration =
                tester
                        .widget<DecoratedBox>(
                          find
                              .descendant(
                                of: button,
                                matching: find.byType(DecoratedBox),
                              )
                              .first,
                        )
                        .decoration
                    as BoxDecoration;
            return decoration.border?.top.width == 2;
          }

          await mouse.down(tester.getCenter(button));
          await mouse.up();
          await tester.pumpAndSettle();
          if (typed) {
            await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
          }
          await mouse.moveTo(tester.getCenter(find.text('Dismiss')));
          await mouse.down(tester.getCenter(find.text('Dismiss')));
          await mouse.up();
          await mouse.moveTo(const Offset(1, 1));
          await tester.pumpAndSettle();
          expect(opener.hasFocus, isTrue);
          expect(
            ring(),
            isFalse,
            reason: 'Returning pointer focus is not keyboard selection.',
          );
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          expect(after.hasFocus, isTrue);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
          await tester.pumpAndSettle();
          expect(opener.hasFocus, isTrue);
          expect(ring(), isTrue);
          await mouse.removePointer();
          await tester.pumpWidget(const SizedBox());
          opener.dispose();
          after.dispose();
        },
      );
    }
  }
}
