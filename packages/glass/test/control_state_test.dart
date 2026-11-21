import 'dart:ui' show SemanticsAction, Tristate;

import 'package:flutter/gestures.dart';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

Widget stateHost(
  Widget child, {
  GlassThemeData theme = const GlassThemeData(),
}) => CupertinoApp(
  home: GlassTheme(
    platform: TargetPlatform.macOS,
    data: theme,
    child: CupertinoPageScaffold(
      child: Center(child: SizedBox(width: 340, child: child)),
    ),
  ),
);

void main() {
  for (final style in GlassButtonStyle.values.where(
    (style) => style != GlassButtonStyle.menu,
  )) {
    testWidgets('mouse activation clears keyboard highlighting for $style', (
      tester,
    ) async {
      final original = FocusManager.instance.highlightStrategy;
      FocusManager.instance.highlightStrategy =
          FocusHighlightStrategy.alwaysTraditional;
      addTearDown(() => FocusManager.instance.highlightStrategy = original);
      final focus = FocusNode();
      addTearDown(focus.dispose);
      var calls = 0;
      await tester.pumpWidget(
        stateHost(
          GlassButton(
            style: style,
            focusNode: focus,
            onPressed: () => calls++,
            child: const Text('Threads'),
          ),
        ),
      );
      final button = find.byType(GlassButton);
      bool hasRing() {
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
        return decoration.border?.top.width == 2 &&
            decoration.border?.top.color ==
                (style == GlassButtonStyle.filled
                    ? const GlassThemeData().accentForeground
                    : const GlassThemeData().focusRing);
      }

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(focus.hasFocus, isTrue);
      expect(hasRing(), isTrue);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(button));
      await mouse.down(tester.getCenter(button));
      await mouse.up();
      await mouse.moveTo(const Offset(1, 1));
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(
        focus.hasFocus,
        isTrue,
        reason: 'Keep keyboard and accessibility focus without a stuck visual ring.',
      );
      expect(hasRing(), isFalse);
      expect(
        tester
            .widget<AnimatedScale>(
              find.descendant(of: button, matching: find.byType(AnimatedScale)),
            )
            .scale,
        1,
      );
      if (style == GlassButtonStyle.glass) {
        expect(
          tester
              .widget<GlassSurface>(
                find.descendant(
                  of: button,
                  matching: find.byType(GlassSurface),
                ),
              )
              .highlighted,
          isFalse,
        );
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(
        hasRing(),
        isTrue,
        reason: 'Keyboard activation restores visible focus.',
      );
      await mouse.removePointer();
    });
  }
  testWidgets('disabling a held button cancels the press and its actions', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    var enabled = true;
    var calls = 0;
    late StateSetter update;
    final after = FocusNode();
    addTearDown(after.dispose);
    await tester.pumpWidget(
      stateHost(
        StatefulBuilder(
          builder: (context, setState) {
            update = setState;
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                GlassButton(
                  onPressed: enabled ? () => calls++ : null,
                  semanticLabel: 'Hold action',
                  child: const Text('Hold'),
                ),
                GlassButton(
                  focusNode: after,
                  onPressed: () {},
                  child: const Text('Continue'),
                ),
              ],
            );
          },
        ),
      ),
    );
    final gesture = await tester.startGesture(
      tester.getCenter(find.text('Hold')),
    );
    await tester.pump(const Duration(milliseconds: 150));
    update(() => enabled = false);
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(calls, 0);
    expect(
      tester
          .getSemantics(find.bySemanticsLabel('Hold action'))
          .getSemanticsData()
          .hasAction(SemanticsAction.tap),
      isFalse,
    );
    expect(
      tester
          .widgetList<AnimatedScale>(find.byType(AnimatedScale))
          .every((scale) => scale.scale == 1),
      isTrue,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(after.hasFocus, isTrue);
    semantics.dispose();
  });

  testWidgets(
    'external segment changes keep keyboard focus on the selected item',
    (tester) async {
      var selected = 'a';
      late StateSetter update;
      await tester.pumpWidget(
        stateHost(
          StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return GlassSegmentedControl<String>(
                segments: const {
                  'a': Text('Alpha'),
                  'b': Text('Beta'),
                  'c': Text('Gamma'),
                },
                selected: selected,
                onChanged: (value) => setState(() => selected = value),
              );
            },
          ),
        ),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(Focus.of(tester.element(find.text('Alpha'))).hasFocus, isTrue);
      update(() => selected = 'c');
      await tester.pumpAndSettle();
      expect(Focus.of(tester.element(find.text('Gamma'))).hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pumpAndSettle();
      expect(selected, 'b');
      expect(Focus.of(tester.element(find.text('Beta'))).hasFocus, isTrue);
    },
  );

  testWidgets('removing the focused segment preserves a usable selection', (
    tester,
  ) async {
    var selected = 'a';
    var includeAlpha = true;
    late StateSetter update;
    await tester.pumpWidget(
      stateHost(
        StatefulBuilder(
          builder: (context, setState) {
            update = setState;
            return GlassSegmentedControl<String>(
              segments: {
                if (includeAlpha) 'a': const Text('Alpha'),
                'b': const Text('Beta'),
                'c': const Text('Gamma'),
              },
              selected: selected,
              onChanged: (value) => setState(() => selected = value),
            );
          },
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    update(() {
      includeAlpha = false;
      selected = 'b';
    });
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(Focus.of(tester.element(find.text('Beta'))).hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(selected, 'c');
  });

  testWidgets(
    'disabled segment groups skip traversal and recover when enabled',
    (tester) async {
      var enabled = false;
      var selected = 1;
      late StateSetter update;
      final after = FocusNode();
      addTearDown(after.dispose);
      await tester.pumpWidget(
        stateHost(
          StatefulBuilder(
            builder: (context, setState) {
              update = setState;
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  GlassSegmentedControl<int>(
                    segments: const {0: Text('First'), 1: Text('Second')},
                    selected: selected,
                    onChanged: enabled
                        ? (value) => setState(() => selected = value)
                        : null,
                  ),
                  GlassButton(
                    focusNode: after,
                    onPressed: () {},
                    child: const Text('After'),
                  ),
                ],
              );
            },
          ),
        ),
      );
      await tester.tap(find.text('First'));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(after.hasFocus, isTrue);
      expect(selected, 1);
      update(() => enabled = true);
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(Focus.of(tester.element(find.text('Second'))).hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await tester.pumpAndSettle();
      expect(selected, 0);
    },
  );

  testWidgets('switch supports pointer, keyboard, semantics and disabling', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    var value = false;
    var enabled = true;
    final changes = <bool>[];
    late StateSetter update;
    final focus = FocusNode();
    addTearDown(focus.dispose);
    await tester.pumpWidget(
      stateHost(
        StatefulBuilder(
          builder: (context, setState) {
            update = setState;
            return GlassSwitch(
              value: value,
              focusNode: focus,
              semanticLabel: 'Notifications',
              onChanged: enabled
                  ? (next) => setState(() {
                      value = next;
                      changes.add(next);
                    })
                  : null,
            );
          },
        ),
      ),
    );
    await tester.tap(find.byType(GlassSwitch));
    await tester.pumpAndSettle();
    expect(value, isTrue);
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(value, isFalse);
    final node = tester.getSemantics(find.bySemanticsLabel('Notifications'));
    node.owner!.performAction(node.id, SemanticsAction.tap);
    await tester.pumpAndSettle();
    expect(value, isTrue);
    expect(
      tester
          .getSemantics(find.bySemanticsLabel('Notifications'))
          .getSemanticsData()
          .flagsCollection
          .isToggled,
      Tristate.isTrue,
    );
    update(() => enabled = false);
    await tester.pumpAndSettle();
    await tester.tap(find.byType(GlassSwitch));
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(changes, [true, false, true]);
    expect(
      tester
          .getSemantics(find.bySemanticsLabel('Notifications'))
          .getSemanticsData()
          .hasAction(SemanticsAction.tap),
      isFalse,
    );
    semantics.dispose();
  });

  testWidgets(
    'switch keyboard focus uses the palette role through theme changes',
    (tester) async {
      final focus = FocusNode();
      addTearDown(focus.dispose);
      final control = GlassSwitch(
        value: true,
        onChanged: (_) {},
        focusNode: focus,
      );
      for (final theme in const [
        GlassThemeData.green(),
        GlassThemeData.orange(),
      ]) {
        await tester.pumpWidget(stateHost(control, theme: theme));
        if (!focus.hasFocus) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        }
        await tester.pumpAndSettle();
        expect(focus.hasFocus, isTrue);
        final paint = find
            .descendant(
              of: find.byType(GlassSwitch),
              matching: find.byType(CustomPaint),
            )
            .last;
        expect(
          tester.renderObject(paint),
          paints..something((method, arguments) {
            if (method != #drawRRect) return false;
            final brush = arguments.last as Paint;
            return brush.style == PaintingStyle.stroke &&
                brush.color.toARGB32() == theme.focusRing.toARGB32();
          }),
        );
      }
    },
  );

  testWidgets('text clear keyboard focus stays in the custom theme', (
    tester,
  ) async {
    final controller = TextEditingController(text: 'Search');
    final focus = FocusNode();
    addTearDown(controller.dispose);
    addTearDown(focus.dispose);
    await tester.pumpWidget(
      stateHost(
        GlassTextField(controller: controller, focusNode: focus),
        theme: const GlassThemeData.orange(),
      ),
    );
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    final decoration = tester
        .widgetList<DecoratedBox>(
          find.descendant(
            of: find.byType(CupertinoButton),
            matching: find.byType(DecoratedBox),
          ),
        )
        .map((box) => box.decoration)
        .whereType<ShapeDecoration>()
        .single;
    final border = decoration.shape as OutlinedBorder;
    expect(border.side.width, greaterThan(0));
    expect(border.side.color, const GlassThemeData.orange().focusRing);
  });

  testWidgets('slider drag callbacks stop after the control is disabled', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    var value = .5;
    var enabled = true;
    late StateSetter update;
    final events = <String>[];
    await tester.pumpWidget(
      stateHost(
        StatefulBuilder(
          builder: (context, setState) {
            update = setState;
            return GlassSlider(
              semanticLabel: 'Volume',
              value: value,
              divisions: 4,
              onChangeStart: (_) => events.add('start'),
              onChanged: enabled
                  ? (next) => setState(() {
                      value = next;
                      events.add('change');
                    })
                  : null,
              onChangeEnd: (_) => events.add('end'),
            );
          },
        ),
      ),
    );
    await tester.drag(find.byType(GlassSlider), const Offset(600, 0));
    await tester.pumpAndSettle();
    expect(value, 1);
    expect(events.first, 'start');
    expect(events, contains('change'));
    expect(events.last, 'end');
    update(() {
      enabled = false;
      value = .5;
    });
    await tester.pumpAndSettle();
    final before = List<String>.of(events);
    await tester.drag(find.byType(GlassSlider), const Offset(-600, 0));
    await tester.pumpAndSettle();
    expect(value, .5);
    expect(events, before);
    final node = tester.getSemantics(find.bySemanticsLabel('Volume'));
    expect(
      node.getSemanticsData().hasAction(SemanticsAction.increase),
      isFalse,
    );
    expect(
      node.getSemanticsData().hasAction(SemanticsAction.decrease),
      isFalse,
    );
    semantics.dispose();
  });

  testWidgets('discrete slider keys start from the displayed tick', (
    tester,
  ) async {
    var value = 36.0;
    final focus = FocusNode();
    addTearDown(focus.dispose);
    await tester.pumpWidget(
      stateHost(
        StatefulBuilder(
          builder: (context, setState) => GlassSlider(
            min: 20,
            max: 80,
            divisions: 6,
            value: value,
            focusNode: focus,
            onChanged: (next) => setState(() => value = next),
          ),
        ),
      ),
    );
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(value, 50);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(value, 40);
  });

  testWidgets('a slider with no range does not take keyboard focus', (
    tester,
  ) async {
    final focus = FocusNode();
    final after = FocusNode();
    addTearDown(focus.dispose);
    addTearDown(after.dispose);
    var changes = 0;
    await tester.pumpWidget(
      stateHost(
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            GlassSlider(
              min: 1,
              max: 1,
              value: 1,
              focusNode: focus,
              onChanged: (_) => changes++,
            ),
            GlassButton(
              focusNode: after,
              onPressed: () {},
              child: const Text('Continue'),
            ),
          ],
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(focus.hasFocus, isFalse);
    expect(after.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    expect(changes, 0);
  });

  testWidgets('clearing with the keyboard returns focus to text editing', (
    tester,
  ) async {
    final controller = TextEditingController(text: 'Search terms');
    final focus = FocusNode();
    addTearDown(controller.dispose);
    addTearDown(focus.dispose);
    final changes = <String>[];
    await tester.pumpWidget(
      stateHost(
        GlassTextField(
          controller: controller,
          focusNode: focus,
          onChanged: changes.add,
        ),
      ),
    );
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(focus.hasFocus, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(controller.text, isEmpty);
    expect(changes, ['']);
    expect(focus.hasFocus, isTrue);
    tester.testTextInput.enterText('New search');
    await tester.pump();
    expect(controller.text, 'New search');
    expect(changes, ['', 'New search']);
  });

  testWidgets('dialogs retain keyboard traversal and restore their opener', (
    tester,
  ) async {
    final opener = FocusNode();
    final first = FocusNode();
    final last = FocusNode();
    addTearDown(opener.dispose);
    addTearDown(first.dispose);
    addTearDown(last.dispose);
    String? result;
    await tester.pumpWidget(
      stateHost(
        Builder(
          builder: (context) => GlassButton(
            focusNode: opener,
            onPressed: () async {
              result = await showGlassDialog<String>(
                context: context,
                builder: (context) => Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    GlassButton(
                      autofocus: true,
                      focusNode: first,
                      onPressed: () {},
                      child: const Text('First action'),
                    ),
                    GlassButton(
                      focusNode: last,
                      onPressed: () => Navigator.of(context).pop('saved'),
                      child: const Text('Save'),
                    ),
                  ],
                ),
              );
            },
            child: const Text('Open'),
          ),
        ),
      ),
    );
    opener.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(first.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(last.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(first.hasFocus, isTrue);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pump();
    expect(last.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(result, 'saved');
    expect(opener.hasFocus, isTrue);
  });

  testWidgets('dialog controls stay above the onscreen keyboard after resize', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      stateHost(
        Builder(
          builder: (context) => GlassButton(
            onPressed: () => showGlassDialog<void>(
              context: context,
              builder: (context) => Column(
                key: const ValueKey('dialog-content'),
                mainAxisSize: MainAxisSize.min,
                children: [
                  const GlassTextField(placeholder: 'Name'),
                  const SizedBox(height: 20),
                  GlassButton(onPressed: () {}, child: const Text('Confirm')),
                ],
              ),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    tester.view.viewInsets = const FakeViewPadding(bottom: 260);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpAndSettle();
    final keyboardTop =
        tester.view.physicalSize.height / tester.view.devicePixelRatio - 260;
    expect(
      tester
          .getRect(
            find.ancestor(
              of: find.byKey(const ValueKey('dialog-content')),
              matching: find.byType(GlassSurface),
            ),
          )
          .bottom,
      lessThanOrEqualTo(keyboardTop - 24),
    );
    expect(tester.takeException(), isNull);
  });
}
