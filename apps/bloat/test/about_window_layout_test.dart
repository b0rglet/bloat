import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/features/about/licenses_panel.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _longName =
    'A very long bundled dependency component name with platform-specific extensions 1.2.3';

class _Bundle extends CachingAssetBundle {
  @override
  Future<ByteData> load(String key) async {
    if (key != 'assets/licenses/notices.json') throw StateError(key);
    return ByteData.sublistView(
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'licenses': [
              {
                'packages': ['Bloat'],
                'text': 'Bloat license fixture',
              },
              {
                'packages': [_longName],
                'text': List.filled(
                  8,
                  'License terms remain selectable and scrollable in the About window.',
                ).join('\n\n'),
              },
            ],
          }),
        ),
      ),
    );
  }
}

// Use the host UI font for Cupertino text so layout tests use real glyph metrics.
Future<File?> _systemUiFont() async {
  final macos = File('/System/Library/Fonts/SFNS.ttf');
  if (macos.existsSync()) return macos;
  if (Platform.isWindows) {
    final fonts = Platform.environment['WINDIR'];
    if (fonts != null) {
      final font = File('$fonts/Fonts/segoeui.ttf');
      if (font.existsSync()) return font;
    }
  }
  if (!Platform.isLinux) return null;
  try {
    final match = await Process.run('fc-match', [
      '--format=%{file}',
      'sans-serif',
    ]);
    final path = match.exitCode == 0 ? (match.stdout as String).trim() : '';
    return path.isNotEmpty && File(path).existsSync() ? File(path) : null;
  } on ProcessException {
    return null;
  }
}

Future<void> _fonts(WidgetTester tester) async {
  await tester.runAsync(() async {
    final file = await _systemUiFont();
    if (file != null) {
      for (final family in [
        '.AppleSystemUIFont',
        '.SF UI Text',
        'CupertinoSystemText',
        'CupertinoSystemDisplay',
      ]) {
        await (FontLoader(family)..addFont(
              Future.value(ByteData.sublistView(file.readAsBytesSync())),
            ))
            .load();
      }
    }
    await (FontLoader('packages/cupertino_icons/CupertinoIcons')..addFont(
          rootBundle.load('packages/cupertino_icons/assets/CupertinoIcons.ttf'),
        ))
        .load();
  });
}

Future<void> _capture(
  WidgetTester tester,
  GlobalKey key,
  String name,
  Object? layoutError,
) async {
  if (!const bool.fromEnvironment('BLOAT_CAPTURE_ABOUT_WINDOW')) return;
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final done = tester.getRect(find.text('Done'));
  await tester.runAsync(() async {
    var root = Directory.current;
    while (!File('${root.path}/AGENTS.md').existsSync()) {
      if (root.parent.path == root.path) {
        throw StateError('Repository root missing');
      }
      root = root.parent;
    }
    final directory = Directory('${root.path}/.tools/about-window-20261111');
    await directory.create(recursive: true);
    final image = await boundary.toImage();
    try {
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      await File('${directory.path}/$name.png').writeAsBytes(
        bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
      );
      await File('${directory.path}/$name.json').writeAsString(
        '${const JsonEncoder.withIndent('  ').convert({
          'viewport': {'width': image.width, 'height': image.height},
          'done': {'left': done.left, 'top': done.top, 'width': done.width, 'height': done.height},
          'layout_error': layoutError?.toString(),
        })}\n',
      );
    } finally {
      image.dispose();
    }
  });
}

void main() {
  for (final scenario in [
    (
      name: 'about-normal',
      size: const Size(620, 700),
      scale: 1.0,
      selected: false,
    ),
    (
      name: 'about-minimum',
      size: const Size(480, 420),
      scale: 1.0,
      selected: false,
    ),
    (
      name: 'about-minimum-2x',
      size: const Size(480, 420),
      scale: 2.0,
      selected: false,
    ),
    (
      name: 'about-long-title-2x',
      size: const Size(480, 420),
      scale: 2.0,
      selected: true,
    ),
  ]) {
    testWidgets(
      '${scenario.name} keeps standalone content and Done reachable',
      (tester) async {
        await _fonts(tester);
        final semantics = tester.ensureSemantics();
        try {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = scenario.selected
              ? const Size(620, 700)
              : scenario.size;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final boundary = GlobalKey();
          final scale = ValueNotifier(scenario.selected ? 1.0 : scenario.scale);
          addTearDown(scale.dispose);
          var dismissals = 0;
          await tester.pumpWidget(
            RepaintBoundary(
              key: boundary,
              child: BloatApplication(
                builder: (context, child) => ValueListenableBuilder<double>(
                  valueListenable: scale,
                  builder: (context, value, _) => MediaQuery(
                    data: MediaQuery.of(context)
                        .copyWith(textScaler: TextScaler.linear(value)),
                    child: child!,
                  ),
                ),
                home: LicensesPanel(
                  standalone: true,
                  onDismiss: () => dismissals++,
                  bundle: _Bundle(),
                  frameworkLicenses: () => const Stream<LicenseEntry>.empty(),
                  saveSource: (_, _) async => false,
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final initialError = tester.takeException();
          if (scenario.selected) {
            await tester.tap(find.text(_longName));
            await tester.pumpAndSettle();
            tester.view.physicalSize = scenario.size;
            scale.value = scenario.scale;
            await tester.pumpAndSettle();
          }
          final error = tester.takeException() ?? initialError;
          await _capture(tester, boundary, scenario.name, error);
          expect(error, isNull);
          expect(find.byType(BloatDialog), findsNothing);
          expect(find.text('Done').hitTestable(), findsOneWidget);
          final done = tester.getRect(find.text('Done'));
          if (scenario.selected) {
            expect(find.byType(BloatSelectableText), findsOneWidget);
            expect(find.text(_longName), findsOneWidget);
            expect(tester.getSemantics(find.text(_longName)).label, _longName);
          } else {
            await tester.ensureVisible(
              find.byKey(const ValueKey('license-search')),
            );
            await tester.pumpAndSettle();
            expect(
              find.byKey(const ValueKey('license-search')).hitTestable(),
              findsOneWidget,
            );
            final component = find.byKey(
              const ValueKey('license-component-$_longName'),
            );
            await tester.scrollUntilVisible(
              component,
              100,
              scrollable: find
                  .descendant(
                    of: find.byType(LicensesPanel),
                    matching: find.byType(Scrollable),
                  )
                  .first,
            );
            await tester.pumpAndSettle();
            expect(component.hitTestable(), findsOneWidget);
            await tester.tap(component);
            await tester.pumpAndSettle();
            expect(find.byType(BloatSelectableText), findsOneWidget);
          }
          expect(tester.getRect(find.text('Done')), done);
          expect(find.text('Done').hitTestable(), findsOneWidget);
          await tester.tap(find.text('Done'));
          await tester.pump();
          expect(dismissals, 1);
          expect(tester.takeException(), isNull);
        } finally {
          semantics.dispose();
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );
  }
}
