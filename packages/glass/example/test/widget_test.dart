import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';
import 'package:glass_example/showcase.dart';

void testOnMac(String description, WidgetTesterCallback callback) =>
    testWidgets(
      description,
      callback,
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );

Finder findGlassTooltip(String message) => find.byWidgetPredicate(
  (widget) => widget is GlassTooltip && widget.message == message,
);

void main() {
  Future<void> show(
    WidgetTester tester, {
    Size size = const Size(1320, 980),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(const GlassShowcaseApp());
    await tester.pumpAndSettle();
  }

  testOnMac('showcase captions respect the macOS minimum custom text size', (
    tester,
  ) async {
    await show(tester);
    final sizes = <String, double>{};
    // These cover the masthead, landscape metadata and all eyebrow labels.
    for (final label in [
      'MATERIAL EXPLORER',
      'PACIFIC NORTHWEST · 6:42 PM',
      'THE MATERIAL',
      'COMFORT',
      '01 / ACTIONS',
      '02 / INPUT',
      '03 / PLAYBACK',
    ]) {
      final paragraph = tester.renderObject<RenderParagraph>(find.text(label));
      sizes[label] = paragraph.text.style!.fontSize!;
    }
    expect(
      sizes.values,
      everyElement(greaterThanOrEqualTo(10)),
      reason:
          'Apple lists 10 pt as the macOS minimum for custom type. '
          'Effective rendered caption sizes: $sizes',
    );
  });

  testOnMac('appearance, material and navigation controls change the preview', (
    tester,
  ) async {
    await show(tester);
    expect(find.text('glass'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('theme-toggle')));
    await tester.pumpAndSettle();
    expect(
      tester.widget<GlassTheme>(find.byType(GlassTheme)).data.brightness,
      Brightness.dark,
    );
    await tester.tap(find.text('Clear'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<GlassToolbar>(find.byType(GlassToolbar)).material,
      GlassMaterial.clear,
    );
    await tester.tap(find.text('Listen'));
    await tester.pumpAndSettle();
    expect(find.text('Let the\nworld\nslow down.'), findsOneWidget);
    expect(
      tester
          .widget<GlassNavigationBar>(find.byType(GlassNavigationBar))
          .selectedIndex,
      2,
    );
    await tester.tap(findGlassTooltip('Share collection'));
    await tester.pumpAndSettle();
    expect(find.text('A view worth sharing.'), findsOneWidget);
    await tester.tap(findGlassTooltip('Close panel'));
    await tester.pumpAndSettle();
    expect(find.text('A view worth sharing.'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testOnMac('search keeps its focus and text while the sample grid changes', (
    tester,
  ) async {
    await show(tester);
    final field = find.byKey(const ValueKey('control-search'));
    await tester.ensureVisible(field);
    await tester.pumpAndSettle();
    await tester.enterText(field, 'Buttons');
    await tester.pumpAndSettle();
    expect(find.text('Buttons'), findsOneWidget);
    expect(find.text('03 / PLAYBACK'), findsNothing);
    expect(find.text('01 / ACTIONS'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Clear text'));
    await tester.pumpAndSettle();
    expect(find.text('03 / PLAYBACK'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testOnMac('editing survives layout breakpoints while filtering the gallery', (
    tester,
  ) async {
    await show(tester);
    final field = find.byKey(const ValueKey('control-search'));
    await tester.ensureVisible(field);
    await tester.enterText(field, 'Playback');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('sample-Buttons')), findsNothing);
    EditableText editor() => tester.widget<EditableText>(
      find.descendant(of: field, matching: find.byType(EditableText)),
    );
    expect(editor().focusNode.hasFocus, isTrue);
    for (final size in [const Size(600, 980), const Size(1320, 980)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(editor().controller.text, 'Playback');
      expect(editor().focusNode.hasFocus, isTrue);
      expect(find.byKey(const ValueKey('sample-Playback')), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });

  testOnMac(
    'comfort settings switch to opaque glass without breaking the controls',
    (tester) async {
      await show(tester);
      await tester.ensureVisible(
        find.byKey(const ValueKey('Reduce transparency')),
      );
      await tester.tap(find.byKey(const ValueKey('Reduce transparency')));
      await tester.pumpAndSettle();
      expect(find.byType(BackdropFilter), findsNothing);
      await tester.tap(find.byKey(const ValueKey('Reduce motion')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<GlassTheme>(find.byType(GlassTheme)).data.reduceMotion,
        isTrue,
      );
      await tester.tap(find.byKey(const ValueKey('Increase contrast')));
      await tester.pumpAndSettle();
      expect(find.byType(BackdropFilter), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testOnMac(
    'custom One Dark Vivid palette changes the whole appearance and can be adjusted',
    (tester) async {
      await show(tester);
      final initial = tester.widget<GlassTheme>(find.byType(GlassTheme)).data;
      await tester.tap(find.text('Custom'));
      await tester.pumpAndSettle();
      GlassThemeData current() =>
          tester.widget<GlassTheme>(find.byType(GlassTheme)).data;
      expect(current().palette, GlassPalette.oneDarkVivid);
      expect(current().palette.background, isNot(initial.palette.background));
      expect(current().palette.material, isNot(initial.palette.material));
      expect(current().palette.foreground, isNot(initial.palette.foreground));
      final stage = tester.getRect(
        find.byKey(const ValueKey('landscape-stage')),
      );
      final inspector = tester.getRect(
        find.byKey(const ValueKey('material-inspector')),
      );
      expect(stage.top, closeTo(inspector.top, .01));
      expect(
        stage.bottom,
        closeTo(inspector.bottom, .01),
        reason: 'Custom theme options should not leave a ragged stage/inspector pair.',
      );
      final depth = find.byKey(const ValueKey('palette-depth-slider'));
      await tester.ensureVisible(depth);
      await tester.tap(depth);
      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await tester.pumpAndSettle();
      expect(current().palette.background, GlassPalette.dark.background);
      expect(current().palette.material, GlassPalette.dark.material);
      await tester.tap(find.byKey(const ValueKey('palette-reset')));
      await tester.pumpAndSettle();
      expect(current().palette, GlassPalette.oneDarkVivid);
      expect(tester.takeException(), isNull);
    },
  );

  testOnMac(
    'Green and Orange palettes recolor the whole showcase and reset accent overrides',
    (tester) async {
      await show(tester);
      await tester.tap(find.text('Custom'));
      await tester.pumpAndSettle();
      final green = find.byKey(const ValueKey('palette-green'));
      await tester.ensureVisible(green);
      await tester.tap(green);
      await tester.pumpAndSettle();
      GlassThemeData current() =>
          tester.widget<GlassTheme>(find.byType(GlassTheme)).data;
      expect(current().palette, GlassPalette.green);
      await tester.ensureVisible(find.bySemanticsLabel('Iris accent'));
      await tester.tap(find.bySemanticsLabel('Iris accent'));
      await tester.pumpAndSettle();
      expect(current().accent, const Color(0xff7654d4));
      final orange = find.byKey(const ValueKey('palette-orange'));
      await tester.ensureVisible(orange);
      await tester.tap(orange);
      await tester.pumpAndSettle();
      expect(current().palette, GlassPalette.orange);
      expect(current().accent, GlassPalette.orange.accent);
      expect(find.byKey(const ValueKey('palette-depth-slider')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('palette-oneDarkVivid')));
      await tester.pumpAndSettle();
      expect(current().palette, GlassPalette.oneDarkVivid);
      expect(
        find.byKey(const ValueKey('palette-depth-slider')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testOnMac('all custom presets fit a narrow window at 200 percent text', (
    tester,
  ) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await show(tester, size: const Size(360, 780));
    await tester.ensureVisible(find.text('Custom'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Custom'));
    await tester.pumpAndSettle();
    for (final name in ['green', 'orange', 'oneDarkVivid']) {
      final preset = find.byKey(ValueKey('palette-$name'));
      await tester.ensureVisible(preset);
      await tester.pumpAndSettle();
      await tester.tap(preset);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.byKey(const ValueKey('control-search')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
  });

  testOnMac(
    'narrow windows and large text remain scrollable without overflows',
    (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await show(tester, size: const Size(400, 780));
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.byKey(const ValueKey('control-search')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.byKey(const ValueKey('play-toggle')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('play-toggle')));
      await tester.pumpAndSettle();
      expect(findGlassTooltip('Pause preview'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testOnMac('capture all five themes for local visual review', (tester) async {
    if (!const bool.fromEnvironment('GLASS_CAPTURE_PREVIEW')) return;
    await tester.runAsync(() async {
      var directory = Directory.current;
      File config;
      while (true) {
        config = File('${directory.path}/.dart_tool/package_config.json');
        if (config.existsSync()) break;
        final parent = directory.parent;
        if (parent.path == directory.path) {
          throw StateError('No workspace package config.');
        }
        directory = parent;
      }
      final packages =
          (jsonDecode(config.readAsStringSync())
                  as Map<String, dynamic>)['packages']
              as List;
      final flutter = packages.cast<Map<String, dynamic>>().singleWhere(
        (p) => p['name'] == 'flutter',
      );
      final root = Uri.directory(
        config.uri.resolve(flutter['rootUri'] as String).toFilePath(),
      );
      final fonts = root.resolve('../../bin/cache/artifacts/material_fonts/');
      final system = File('/System/Library/Fonts/SFNS.ttf');
      for (final entry in {
        '.AppleSystemUIFont': system.existsSync()
            ? system
            : File.fromUri(fonts.resolve('Roboto-Regular.ttf')),
        '.SF UI Text': system.existsSync()
            ? system
            : File.fromUri(fonts.resolve('Roboto-Regular.ttf')),
        'CupertinoSystemText': system.existsSync()
            ? system
            : File.fromUri(fonts.resolve('Roboto-Regular.ttf')),
        'CupertinoSystemDisplay': system.existsSync()
            ? system
            : File.fromUri(fonts.resolve('Roboto-Regular.ttf')),
      }.entries) {
        await (FontLoader(entry.key)..addFont(
              Future.value(ByteData.sublistView(entry.value.readAsBytesSync())),
            ))
            .load();
      }
      await (FontLoader('packages/cupertino_icons/CupertinoIcons')..addFont(
            rootBundle.load(
              'packages/cupertino_icons/assets/CupertinoIcons.ttf',
            ),
          ))
          .load();
    });
    tester.view.physicalSize = const Size(1320, 1240);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final boundary = GlobalKey();
    final previousShadows = debugDisableShadows;
    debugDisableShadows = false;
    try {
      await tester.pumpWidget(
        RepaintBoundary(key: boundary, child: const GlassShowcaseApp()),
      );
      await tester.pumpAndSettle();
      Future<void> capture(String name) async {
        final render =
            boundary.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        await tester.runAsync(() async {
          final image = await render.toImage(pixelRatio: 1.5);
          final data = await image.toByteData(format: ui.ImageByteFormat.png);
          final file = File('build/previews/glass-$name.png');
          await file.parent.create(recursive: true);
          await file.writeAsBytes(data!.buffer.asUint8List());
          image.dispose();
        });
      }

      await capture('light');
      await tester.tap(find.byKey(const ValueKey('theme-toggle')));
      await tester.pumpAndSettle();
      await capture('dark');
      await tester.tap(find.text('Custom'));
      await tester.pumpAndSettle();
      await capture('oneDarkVivid');
      for (final name in ['green', 'orange']) {
        await tester.tap(find.byKey(ValueKey('palette-$name')));
        await tester.pumpAndSettle();
        await capture(name);
        final contrast = find.byKey(const ValueKey('Increase contrast'));
        await tester.tap(contrast);
        await tester.pumpAndSettle();
        await capture('$name-high-contrast');
        await tester.tap(contrast);
        await tester.pumpAndSettle();
      }
    } finally {
      debugDisableShadows = previousShadows;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
  });
}
