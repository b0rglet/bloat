import 'dart:ui' show SemanticsAction, Tristate;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/rendering.dart' show SelectedContent;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

Widget host(
  Widget child, {
  GlassThemeData theme = const GlassThemeData(),
  bool highContrast = false,
  bool disableAnimations = false,
}) => CupertinoApp(
  home: Builder(
    builder: (context) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        highContrast: highContrast,
        disableAnimations: disableAnimations,
      ),
      child: GlassTheme(
        platform: TargetPlatform.macOS,
        data: theme,
        child: CupertinoPageScaffold(
          child: Center(child: SizedBox(width: 440, child: child)),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets(
    'reduced transparency and system high contrast remove backdrop filtering',
    (tester) async {
      const surface = GlassSurface(
        padding: EdgeInsets.all(24),
        child: Text('Legible content'),
      );
      await tester.pumpWidget(host(surface));
      expect(find.byType(BackdropFilter), findsOneWidget);
      await tester.pumpWidget(
        host(surface, theme: const GlassThemeData(reduceTransparency: true)),
      );
      expect(find.byType(BackdropFilter), findsNothing);
      expect(find.text('Legible content'), findsOneWidget);
      await tester.pumpWidget(host(surface, highContrast: true));
      expect(find.byType(BackdropFilter), findsNothing);
    },
  );

  testWidgets(
    'buttons support pointer, keyboard and disabled state without repeat activation',
    (tester) async {
      var calls = 0;
      final focus = FocusNode();
      addTearDown(focus.dispose);
      Widget button(bool enabled) => GlassButton(
        focusNode: focus,
        onPressed: enabled ? () => calls++ : null,
        child: const Text('Action'),
      );
      await tester.pumpWidget(host(button(true)));
      await tester.tap(find.text('Action'));
      await tester.pumpAndSettle();
      expect(calls, 1);
      focus.requestFocus();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      expect(calls, 2);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      expect(calls, 3);
      await tester.pumpWidget(host(button(false)));
      await tester.tap(find.text('Action'));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(calls, 3);
      await tester.pumpAndSettle();
    },
  );

  testWidgets('icon controls expose their label and accessibility action', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final focus = FocusNode();
    addTearDown(focus.dispose);
    await tester.pumpWidget(
      host(
        GlassIconButton(
          icon: CupertinoIcons.info_circle,
          label: 'Open inspector',
          onPressed: () {},
          focusNode: focus,
        ),
      ),
    );
    final node = tester.getSemantics(find.bySemanticsLabel('Open inspector'));
    expect(node.getSemanticsData().label, 'Open inspector');
    expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    focus.requestFocus();
    await tester.pump();
    expect(
      tester
          .getSemantics(find.bySemanticsLabel('Open inspector'))
          .getSemanticsData()
          .flagsCollection
          .isFocused,
      Tristate.isTrue,
    );
    semantics.dispose();
  });

  testWidgets('icon buttons announce their label once, without a tooltip', (
    tester,
  ) async {
    // iOS joins a node's label and tooltip, and Windows appends the tooltip
    // to the name, so the same text in both is read twice.
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      host(
        GlassIconButton(
          icon: CupertinoIcons.xmark,
          label: 'Close',
          onPressed: () {},
        ),
      ),
    );
    final data = tester
        .getSemantics(find.bySemanticsLabel('Close'))
        .getSemanticsData();
    expect(data.label, 'Close');
    expect(data.tooltip, isEmpty);
    semantics.dispose();
  });

  testWidgets('button labels stay out of a surrounding text selection', (
    tester,
  ) async {
    SelectedContent? selected;
    await tester.pumpWidget(
      host(
        SelectableRegion(
          selectionControls: emptyTextSelectionControls,
          onSelectionChanged: (value) => selected = value,
          child: Column(
            children: [
              const Text('Message body'),
              GlassButton(onPressed: () {}, child: const Text('Retry send')),
              GlassButton(
                style: GlassButtonStyle.plain,
                onPressed: () {},
                child: const Text('All reactions…'),
              ),
            ],
          ),
        ),
      ),
    );
    tester
        .state<SelectableRegionState>(find.byType(SelectableRegion))
        .selectAll(SelectionChangedCause.keyboard);
    await tester.pump();
    expect(selected?.plainText, 'Message body');
  });

  testWidgets('reduced motion removes the button press scale', (tester) async {
    await tester.pumpWidget(
      host(
        GlassButton(onPressed: () {}, child: const Text('Press')),
        theme: const GlassThemeData(reduceMotion: true),
      ),
    );
    final gesture = await tester.startGesture(
      tester.getCenter(find.text('Press')),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.widget<AnimatedScale>(find.byType(AnimatedScale)).scale, 1);
    await gesture.up();
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      host(
        GlassButton(onPressed: () {}, child: const Text('Press')),
        disableAnimations: true,
      ),
    );
    final second = await tester.startGesture(
      tester.getCenter(find.text('Press')),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.widget<AnimatedScale>(find.byType(AnimatedScale)).scale, 1);
    await second.up();
    await tester.pumpAndSettle();
  });

  testWidgets(
    'text clearing notifies the host and never disposes its controller',
    (tester) async {
      final controller = TextEditingController(text: 'Prism');
      final changes = <String>[];
      await tester.pumpWidget(
        host(GlassTextField(controller: controller, onChanged: changes.add)),
      );
      await tester.tap(find.bySemanticsLabel('Clear text'));
      await tester.pump();
      expect(controller.text, isEmpty);
      expect(changes, ['']);
      await tester.pumpWidget(const SizedBox.shrink());
      controller.text = 'Still owned by the host';
      expect(controller.text, 'Still owned by the host');
      controller.dispose();
    },
  );

  testWidgets(
    'text controller ownership can change without losing the latest value',
    (tester) async {
      final external = TextEditingController(text: 'External value');
      await tester.pumpWidget(host(const GlassTextField()));
      await tester.enterText(find.byType(CupertinoTextField), 'Internal value');
      await tester.pumpWidget(host(GlassTextField(controller: external)));
      expect(find.text('External value'), findsOneWidget);
      external.text = 'Latest external value';
      await tester.pump();
      await tester.pumpWidget(host(const GlassTextField()));
      expect(find.text('Latest external value'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      external.dispose();
    },
  );

  testWidgets(
    'slider keyboard adjustments use discrete steps and respect bounds',
    (tester) async {
      var value = .5;
      var changes = 0;
      final focus = FocusNode();
      addTearDown(focus.dispose);
      await tester.pumpWidget(
        host(
          StatefulBuilder(
            builder: (context, setState) => GlassSlider(
              value: value,
              divisions: 10,
              semanticLabel: 'Volume',
              focusNode: focus,
              onChanged: (next) => setState(() {
                value = next;
                changes++;
              }),
            ),
          ),
        ),
      );
      focus.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(value, closeTo(.6, .0001));
      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await tester.pump();
      expect(value, 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.end);
      await tester.pump();
      expect(value, 1);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      expect(value, 1);
      expect(changes, 3);
    },
  );

  testWidgets('segmented selection only reports actual changes', (
    tester,
  ) async {
    var selected = 'regular';
    final changes = <String>[];
    await tester.pumpWidget(
      host(
        StatefulBuilder(
          builder: (context, setState) => GlassSegmentedControl<String>(
            segments: const {
              'regular': Text('Regular'),
              'clear': Text('Clear'),
            },
            selected: selected,
            onChanged: (next) => setState(() {
              selected = next;
              changes.add(next);
            }),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Regular'));
    await tester.pumpAndSettle();
    expect(changes, isEmpty);
    await tester.tap(find.text('Clear'));
    await tester.pumpAndSettle();
    expect(selected, 'clear');
    expect(changes, ['clear']);
  });

  testWidgets('glass dialogs preserve the theme and dismiss with Escape', (
    tester,
  ) async {
    await tester.pumpWidget(
      host(
        Builder(
          builder: (context) => GlassButton(
            onPressed: () => showGlassDialog<void>(
              context: context,
              builder: (context) => const Text('Glass panel'),
            ),
            child: const Text('Open'),
          ),
        ),
        theme: const GlassThemeData(reduceTransparency: true),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('Glass panel'), findsOneWidget);
    expect(find.byType(BackdropFilter), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('Glass panel'), findsNothing);
  });

  test('filled buttons choose a readable foreground across accent colors', () {
    for (final color in [
      const Color(0xff0068e8),
      const Color(0xffe6cb89),
      const Color(0xff7654d4),
      const Color(0xff000000),
      const Color(0xffffffff),
    ]) {
      final theme = GlassThemeData(accent: color);
      final a = color.computeLuminance(),
          b = theme.accentForeground.computeLuminance();
      final contrast = ((a > b ? a : b) + .05) / ((a < b ? a : b) + .05);
      expect(contrast, greaterThanOrEqualTo(4.5));
    }
  });
}
