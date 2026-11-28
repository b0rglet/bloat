import 'support/glass_finders.dart';

import 'dart:io';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:bloat/app/native_widgets.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:bloat/features/timeline/conversation_view.dart';

import 'support/generic_platform.dart';

void main() {
  useGenericPlatform();
  Future<void> showApp(WidgetTester tester, {PreviewBackend? backend}) async {
    tester.view.physicalSize = const Size(1180, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      BloatApp(initialBackend: backend ?? PreviewBackend()),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
  }

  genericTestWidgets('Enter queues one message and clears the composer', (
    tester,
  ) async {
    await showApp(tester);
    final input = find.byKey(const ValueKey('message-input'));
    await tester.enterText(input, 'A message from the keyboard');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('A message from the keyboard'), findsOneWidget);
    expect(tester.widget<BloatTextField>(input).controller!.text, isEmpty);
    expect(tester.takeException(), isNull);
  });

  genericTestWidgets(
    'Shift Enter does not send, and drafts survive room switching',
    (tester) async {
      await showApp(tester);
      final input = find.byKey(const ValueKey('message-input'));
      await tester.enterText(input, 'A draft in General');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(
        find.widgetWithText(MessageRow, 'A draft in General'),
        findsNothing,
      );
      final saved = tester.widget<BloatTextField>(input).controller!.text;
      await tester.tap(find.text('Design studio'));
      await tester.pumpAndSettle();
      await tester.enterText(input, 'A different draft');
      await tester.tap(find.text('General').first);
      await tester.pumpAndSettle();
      expect(tester.widget<BloatTextField>(input).controller!.text, saved);
    },
  );

  genericTestWidgets('macOS Control F moves the caret while typing', (
    tester,
  ) async {
    await showApp(tester);
    final input = find.byKey(const ValueKey('message-input'));
    await tester.enterText(input, 'native editing');
    final editing = tester.widget<BloatTextField>(input).controller!;
    editing.selection = const TextSelection.collapsed(offset: 1);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(editing.selection.baseOffset, 2);
    expect(find.text('Search cached messages'), findsNothing);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  genericTestWidgets(
    'large fixtures keep message widgets limited to the viewport',
    (tester) async {
      await showApp(
        tester,
        backend: PreviewBackend(roomCount: 1000, historySize: 100000),
      );
      expect(find.byType(MessageRow).evaluate().length, lessThan(40));
      expect(find.text('1000'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets('preview can be rendered for local visual review', (
    tester,
  ) async {
    const captureEnabled = bool.fromEnvironment('BLOAT_CAPTURE_PREVIEW');
    if (!captureEnabled) return;
    await tester.runAsync(() async {
      var root = Directory.current;
      while (!File('${root.path}/.dart_tool/package_config.json')
          .existsSync()) {
        if (root.parent.path == root.path) {
          throw StateError('Workspace package configuration missing.');
        }
        root = root.parent;
      }
      final config = jsonDecode(
        File('${root.path}/.dart_tool/package_config.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      final flutter = (config['packages'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((package) => package['name'] == 'flutter');
      final fonts = Uri.directory(
        Uri.parse(flutter['rootUri'] as String).toFilePath(),
      ).resolve('../../bin/cache/artifacts/material_fonts/');
      final localFonts = {
        'Roboto': File.fromUri(fonts.resolve('Roboto-Regular.ttf')),
        'MaterialIcons': File.fromUri(
          fonts.resolve('MaterialIcons-Regular.otf'),
        ),
        'monospace': File('/System/Library/Fonts/SFNSMono.ttf'),
        'CupertinoSystemText': File('/System/Library/Fonts/SFNS.ttf'),
        '.AppleSystemUIFont': File('/System/Library/Fonts/SFNS.ttf'),
        'CupertinoSystemDisplay': File('/System/Library/Fonts/SFNS.ttf'),
        'Apple Color Emoji': File(
          '/System/Library/Fonts/Apple Color Emoji.ttc',
        ),
      };
      for (final entry in localFonts.entries) {
        if (!entry.value.existsSync()) continue;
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
    tester.view.physicalSize = const Size(1180, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final key = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
        child: BloatApp(initialBackend: PreviewBackend()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
    Future<void> capture(String name) async {
      final boundary =
          key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      await tester.runAsync(() async {
        final image = await boundary.toImage();
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await Directory('build/previews').create(recursive: true);
        await File('build/previews/bloat-$name.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
        image.dispose();
      });
    }

    await capture('dark');
    for (final entry in {
      'Light': 'light',
      'One Dark Vivid': 'oneDarkVivid',
      'Green': 'green',
      'Orange': 'orange',
    }.entries) {
      await tester.tap(findGlassTooltip('Appearance'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(entry.key));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      await capture(entry.value);
      await tester.tap(findGlassTooltip('Room details'));
      await tester.pumpAndSettle();
      await capture('${entry.value}-details');
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
