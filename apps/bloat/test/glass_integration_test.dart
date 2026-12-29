import 'dart:ui' show PointerDeviceKind;

import 'support/glass_finders.dart';

import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

import 'support/generic_platform.dart';

void main() {
  useGenericPlatform();
  genericTestWidgets('help tags use each selected palette', (tester) async {
    for (final palette in BloatPalette.values) {
      final preferences = AppearancePreferences(palette: palette);
      final data = bloatGlassTheme(preferences);
      await tester.pumpWidget(
        BloatApplication(
          theme: bloatTheme(
            data.brightness,
            glass: data,
            preferences: preferences,
          ),
          home: const Center(
            child: GlassTooltip(
              message: 'Native help',
              child: SizedBox(width: 40, height: 40),
            ),
          ),
        ),
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(1, 1));
      await mouse.moveTo(tester.getCenter(find.byType(GlassTooltip)));
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      final text = tester.widget<Text>(find.text('Native help'));
      expect(text.style!.color, data.palette.foreground, reason: palette.name);
      final box = find
          .ancestor(
            of: find.text('Native help'),
            matching: find.byType(DecoratedBox),
          )
          .first;
      expect(
        (tester.widget<DecoratedBox>(box).decoration as BoxDecoration).color,
        data.palette.material,
        reason: palette.name,
      );
      await mouse.removePointer();
      await tester.pumpWidget(const SizedBox());
    }
  });

  genericTestWidgets(
    'glass login preserves form validation and sign-in errors',
    (tester) async {
      tester.view.physicalSize = const Size(900, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var attempts = 0;
      await tester.pumpWidget(
        BloatApp(
          restoreSession: () async => null,
          signIn:
              ({
                required homeserver,
                required username,
                required password,
              }) async {
                attempts++;
                throw const ChatFailure('Fixture sign-in refused');
              },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(GlassSurface), findsOneWidget);
      await tester.ensureVisible(find.text('Sign in'));
      await tester.tap(find.text('Sign in'));
      await tester.pumpAndSettle();
      expect(attempts, 0);
      expect(find.textContaining('Enter your').evaluate().length, 2);
      await tester.enterText(
        find.byType(BloatTextFormField).at(1),
        '@test:example.test',
      );
      await tester.enterText(
        find.byType(BloatTextFormField).at(2),
        'fixture-only',
      );
      await tester.ensureVisible(find.text('Sign in'));
      await tester.tap(find.text('Sign in'));
      await tester.pumpAndSettle();
      expect(attempts, 1);
      expect(find.text('Fixture sign-in refused'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  Future<void> showApp(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1180, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(BloatApp(initialBackend: PreviewBackend()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  }

  genericTestWidgets('disabled busy buttons keep readable indicator ink', (
    tester,
  ) async {
    const theme = GlassThemeData.green();
    await tester.pumpWidget(
      BloatApplication(
        home: GlassTheme(
          data: theme,
          child: const CupertinoPageScaffold(
            child: BloatButton(
              onPressed: null,
              child: BloatActivityIndicator(),
            ),
          ),
        ),
      ),
    );
    final element = tester.element(find.byType(BloatActivityIndicator));
    final ink = BloatControlInk.maybeOf(element)!;
    var background = theme.palette.background;
    element.visitAncestorElements((ancestor) {
      if (ancestor.widget case DecoratedBox(
        decoration: BoxDecoration(color: final Color color),
      )) {
        background = Color.alphaBlend(color, background);
        return false;
      }
      return true;
    });
    final a = ink.computeLuminance(), b = background.computeLuminance();
    expect(
      ((a > b ? a : b) + .05) / ((a > b ? b : a) + .05),
      greaterThanOrEqualTo(3),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  genericTestWidgets(
    'switch rows and their native control each change policy once',
    (tester) async {
      var value = false, enabled = true;
      var changes = 0;
      late StateSetter update;
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: StatefulBuilder(
              builder: (context, setState) {
                update = setState;
                return BloatSwitchTile(
                  title: const Text('Test setting'),
                  value: value,
                  onChanged: !enabled
                      ? null
                      : (next) => setState(() {
                          value = next;
                          changes++;
                        }),
                );
              },
            ),
          ),
        ),
      );
      await tester.tap(find.text('Test setting'));
      await tester.pumpAndSettle();
      expect(value, isTrue);
      expect(changes, 1);
      await tester.tap(find.byType(GlassSwitch));
      await tester.pumpAndSettle();
      expect(value, isFalse);
      expect(changes, 2);
      update(() => enabled = false);
      await tester.pump();
      await tester.tap(find.text('Test setting'));
      await tester.pumpAndSettle();
      expect(changes, 2);
    },
  );

  genericTestWidgets(
    'glass chrome leaves IRC message rows free of backdrop filters',
    (tester) async {
      await showApp(tester);
      expect(
        find.byType(GlassSurface).evaluate().length,
        greaterThanOrEqualTo(2),
      );
      expect(
        find.byType(BackdropFilter).evaluate().length,
        lessThanOrEqualTo(3),
      );
      for (final row in find.byType(MessageRow).evaluate()) {
        expect(
          find.descendant(
            of: find.byWidget(row.widget),
            matching: find.byType(BackdropFilter),
          ),
          findsNothing,
        );
      }
      final context = tester.element(
        find.byKey(const ValueKey('message-input')),
      );
      expect(
        BloatTheme.of(context).colors.accent,
        GlassTheme.of(context).accent,
      );
    },
  );

  genericTestWidgets(
    'appearance palettes reach chat without losing drafts or read shielding',
    (tester) async {
      await showApp(tester);
      final input = find.byKey(const ValueKey('message-input'));
      await tester.enterText(input, 'Keep this draft');
      final controller = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .controller;
      await tester.tap(findGlassTooltip('Appearance'));
      await tester.pumpAndSettle();
      expect(controller.conversationObscured.value, isTrue);
      for (final entry in const {
        'Light': BloatPalette.light,
        'One Dark Vivid': BloatPalette.oneDarkVivid,
        'Green': BloatPalette.green,
        'Orange': BloatPalette.orange,
        'Alpenglow': BloatPalette.alpenglow,
        'Dark': BloatPalette.dark,
      }.entries) {
        await tester.tap(find.text(entry.key));
        await tester.pumpAndSettle();
        final actual = GlassTheme.of(tester.element(input)).palette;
        final expected = bloatGlassTheme(
          AppearancePreferences(palette: entry.value),
        ).palette;
        expect(actual.accent, expected.accent);
        expect(actual.background, expected.background);
        expect(actual.material, expected.material);
        if (entry.value == BloatPalette.green ||
            entry.value == BloatPalette.orange) {
          final row = find
              .byType(MessageRow)
              .evaluate()
              .map((e) => e.widget as MessageRow)
              .firstWhere((w) => !w.message.isOwn);
          final name = find.descendant(
            of: find.byWidget(row),
            matching: find.text(row.message.senderName),
          );
          expect(tester.widget<Text>(name).style!.color, expected.accent);
        }
        expect(
          tester.widget<BloatTextField>(input).controller!.text,
          'Keep this draft',
        );
      }
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(controller.conversationObscured.value, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'reduce transparency removes glass filters across the app and dialog',
    (tester) async {
      await showApp(tester);
      await tester.tap(findGlassTooltip('Appearance'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Reduce transparency'));
      await tester.tap(find.text('Reduce transparency'));
      await tester.pumpAndSettle();
      expect(find.byType(BackdropFilter), findsNothing);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.byType(BackdropFilter), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'appearance works in a smaller window with enlarged text and Escape',
    (tester) async {
      await showApp(tester);
      tester.view.physicalSize = const Size(760, 640);
      tester.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpAndSettle();
      await tester.tap(findGlassTooltip('Appearance'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Orange'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Reduce motion'));
      await tester.tap(find.text('Reduce motion'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Reduce motion'), findsNothing);
      expect(
        tester
            .widget<DesktopShell>(find.byType(DesktopShell))
            .controller
            .conversationObscured
            .value,
        isFalse,
      );
    },
  );

  genericTestWidgets('icon and menu buttons announce their name once', (
    tester,
  ) async {
    // iOS joins a node's label and tooltip, and Windows appends the tooltip
    // to the name, so the same text in both is read twice.
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      BloatApplication(
        home: Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              BloatIconButton(
                tooltip: 'Add account',
                onPressed: () {},
                icon: const Icon(CupertinoIcons.person_add),
              ),
              BloatMenuButton<int>(
                tooltip: 'Filter conversations',
                icon: const Icon(CupertinoIcons.line_horizontal_3_decrease),
                itemBuilder: (_) => const [
                  BloatMenuItem(value: 1, child: Text('All')),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    for (final name in ['Add account', 'Filter conversations']) {
      final data = tester
          .getSemantics(find.bySemanticsLabel(name))
          .getSemanticsData();
      expect(data.label, name);
      expect(data.tooltip, isEmpty, reason: name);
    }
    semantics.dispose();
  });

  genericTestWidgets(
    'system Increase Contrast removes app and dialog filters',
    (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(highContrast: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await showApp(tester);
      expect(find.byType(BackdropFilter), findsNothing);
      await tester.tap(findGlassTooltip('Appearance'));
      await tester.pumpAndSettle();
      expect(find.byType(BackdropFilter), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
