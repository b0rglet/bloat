import 'dart:async';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/chrome.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glass/glass.dart';

import 'notification_coordinator_test.dart' show TestDesktop;
import 'support/fake_app_windows.dart';

const _methods = MethodChannel('dev.slopbot.desktop_services/methods');
const _events = MethodChannel('dev.slopbot.desktop_services/events');

Future<void> _emit(WidgetTester tester, Map<String, Object> event) async {
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    _events.name,
    const StandardMethodCodec().encodeSuccessEnvelope(event),
    (_) {},
  );
  await tester.pump();
}

class _Windows extends FakeAppWindows {
  _Windows(super.main);
  final materials = <bool>[];
  Completer<void>? glassGate;
  @override
  Future<void> setAppearance({
    required bool dark,
    required int backgroundArgb,
    bool glass = false,
  }) async {
    materials.add(glass);
    if (glass) await glassGate?.future;
  }
}

void main() {
  testWidgets('material transitions preserve sidebar scroll, text and focus', (
    tester,
  ) async {
    Future<void> present({
      bool native = false,
      bool opaque = false,
      BloatPalette palette = BloatPalette.dark,
    }) => tester.pumpWidget(
      BloatApplication(
        nativeBackdrop: native,
        theme: bloatTheme(
          Brightness.dark,
          glass: bloatGlassTheme(
            AppearancePreferences(palette: palette, reduceTransparency: opaque),
          ),
        ),
        home: BloatChromeSurface(
          role: BloatChromeRole.sidebar,
          child: Column(
            children: [
              const BloatTextField(placeholder: 'Find a conversation'),
              Expanded(
                child: ListView(
                  children: [
                    for (var i = 0; i < 100; i++)
                      SizedBox(height: 30, child: Text('Room $i')),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await present();
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView), const Offset(0, -600));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(BloatTextField), 'saved query');
    await tester.pump();
    final scroll = tester.state<ScrollableState>(
      find.descendant(
        of: find.byType(ListView),
        matching: find.byType(Scrollable),
      ),
    );
    final pixels = scroll.position.pixels;
    expect(pixels, greaterThan(0));
    for (final change in [
      () => present(native: true),
      () => present(native: true, opaque: true),
      () => present(opaque: true),
      () => present(),
      () => present(native: true, palette: BloatPalette.green),
      () => present(native: true, palette: BloatPalette.orange),
      () => present(native: true),
    ]) {
      await change();
      await tester.pump();
      expect(scroll.mounted, isTrue);
      expect(scroll.position.pixels, pixels);
      final field = tester.widget<EditableText>(find.byType(EditableText));
      expect(field.controller.text, 'saved query');
      expect(field.focusNode.hasFocus, isTrue);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets('window focus observes only the macOS native owner', (
      tester,
    ) async {
      final calls = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_methods, (call) async {
        calls.add(call.method);
        return {'focused': true, 'visible': true};
      });
      messenger.setMockMethodCallHandler(_events, (_) async => null);
      addTearDown(() {
        messenger.setMockMethodCallHandler(_methods, null);
        messenger.setMockMethodCallHandler(_events, null);
      });
      await tester.pumpWidget(
        BloatApplication(
          nativeWindow: true,
          home: Builder(
            builder: (context) => Text(
              GlassTheme.of(context).windowActive ? 'active' : 'inactive',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('active'), findsOneWidget);
      if (platform == TargetPlatform.macOS) {
        expect(calls, everyElement('window.state'));
        await _emit(tester, {'type': 'focus', 'focused': false});
        expect(find.text('inactive'), findsOneWidget);
        await _emit(tester, {'type': 'focus', 'focused': true});
        expect(find.text('active'), findsOneWidget);
      } else {
        expect(calls, isEmpty);
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(platform));

    testWidgets('always-visible scrollbars respect the platform gate', (
      tester,
    ) async {
      await tester.pumpWidget(
        BloatApplication(
          alwaysShowScrollbars: true,
          home: ListView(
            children: [for (var i = 0; i < 100; i++) Text('row $i')],
          ),
        ),
      );
      await tester.pumpAndSettle();
      if (platform == TargetPlatform.macOS) {
        expect(
          tester
              .widget<CupertinoScrollbar>(find.byType(CupertinoScrollbar))
              .thumbVisibility,
          isTrue,
        );
      } else {
        expect(find.byType(CupertinoScrollbar), findsNothing);
      }
    }, variant: TargetPlatformVariant.only(platform));
  }

  testWidgets(
    'OS preferences and material acknowledgements keep opaque choices solid',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        _methods,
        (call) async => switch (call.method) {
          'display.preferences' => {
            'reduceTransparency': true,
            'alwaysShowScrollbars': true,
          },
          'window.state' => {'focused': true, 'visible': true},
          _ => null,
        },
      );
      messenger.setMockMethodCallHandler(_events, (_) async => null);
      addTearDown(() {
        messenger.setMockMethodCallHandler(_methods, null);
        messenger.setMockMethodCallHandler(_events, null);
      });
      final windows = _Windows(tester.view);
      await tester.pumpWidget(
        BloatApp(
          initialBackend: PreviewBackend(),
          desktopServices: TestDesktop(),
          windows: windows,
        ),
        wrapWithView: false,
      );
      await tester.pumpAndSettle();
      final shell = find.byType(DesktopShell);
      expect(GlassTheme.of(tester.element(shell)).reduceTransparency, isTrue);
      expect(
        BloatChromeScope.alwaysShowScrollbarsOf(tester.element(shell)),
        isTrue,
      );
      expect(windows.materials, everyElement(false));

      windows.glassGate = Completer<void>();
      await _emit(tester, {
        'type': 'displayPreferences',
        'reduceTransparency': false,
        'alwaysShowScrollbars': true,
      });
      await tester.pumpAndSettle();
      expect(windows.materials.last, isTrue);
      expect(BloatChromeScope.nativeBackdropOf(tester.element(shell)), isFalse);

      tester.widget<DesktopShell>(shell).onAppearanceChanged!(
        const AppearancePreferences(palette: BloatPalette.green),
      );
      await tester.pumpAndSettle();
      expect(windows.materials.last, isFalse);
      windows.glassGate!.complete();
      await tester.pumpAndSettle();
      expect(BloatChromeScope.nativeBackdropOf(tester.element(shell)), isFalse);
      expect(find.byType(BackdropFilter), findsNothing);

      tester.widget<DesktopShell>(shell).onAppearanceChanged!(
        const AppearancePreferences(palette: BloatPalette.alpenglow),
      );
      await tester.pumpAndSettle();
      expect(windows.materials.last, isFalse);
      expect(BloatChromeScope.nativeBackdropOf(tester.element(shell)), isFalse);
      tester.widget<DesktopShell>(shell).onAppearanceChanged!(
        const AppearancePreferences(palette: BloatPalette.dark),
      );
      await tester.pumpAndSettle();
      expect(windows.materials.last, isTrue);
      expect(BloatChromeScope.nativeBackdropOf(tester.element(shell)), isTrue);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );
}
