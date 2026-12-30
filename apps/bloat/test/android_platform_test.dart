import 'dart:async';
import 'dart:ui' show DisplayFeature, DisplayFeatureState, DisplayFeatureType;

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_app.dart';
import 'package:bloat/app/scroll_behavior.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:bloat/features/rooms/mobile_spaces.dart';
import 'package:bloat/platform/mobile_platform.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('iOS and Android are the mobile platforms', () {
    for (final platform in TargetPlatform.values) {
      expect(
        isMobilePlatform(platform),
        platform == TargetPlatform.iOS || platform == TargetPlatform.android,
        reason: platform.name,
      );
    }
  });

  testWidgets('Android scrolls with its own physics, not the macOS fallback', (
    tester,
  ) async {
    late BuildContext context;
    await tester.pumpWidget(
      Builder(
        builder: (c) {
          context = c;
          return const SizedBox();
        },
      ),
    );
    expect(
      const BloatScrollBehavior().getPlatform(context),
      TargetPlatform.android,
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets(
    'an Android phone gets the mobile shell without desktop notifications',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(412, 915);
      tester.view.viewPadding = const FakeViewPadding(top: 48, bottom: 24);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        BloatApp(initialBackend: ThreadedPreviewBackend()),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('mobile-tab-Settings')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('mobile-tab-Account')));
      await tester.pumpAndSettle();
      expect(find.text('Desktop notifications'), findsNothing);
      expect(find.textContaining('desktop notifications'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('mobile-tab-Chats')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('General'));
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('message-input'));
      expect(input.hitTestable(), findsOneWidget);
      // Opening a room on a phone must not raise the keyboard by itself.
      expect(tester.testTextInput.isVisible, isFalse);
      // Attachments offer the system photo picker and the document picker.
      await tester.tap(find.byKey(const ValueKey('mobile-attach')));
      await tester.pumpAndSettle();
      expect(find.text('Photos and Videos'), findsOneWidget);
      expect(find.text('Browse Files'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Cancel'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  DisplayFeature fold(DisplayFeatureState state) => DisplayFeature(
    bounds: const Rect.fromLTWH(0, 459, 412, 0),
    type: DisplayFeatureType.fold,
    state: state,
  );

  testWidgets('a flip phone lying flat keeps the layout of other phones', (
    tester,
  ) async {
    tester.view.devicePixelRatio = tester.view.display.devicePixelRatio = 1;
    tester.view.physicalSize = tester.view.display.size = const Size(412, 919);
    tester.view.viewPadding = const FakeViewPadding(top: 40, bottom: 24);
    addTearDown(tester.view.reset);
    addTearDown(tester.view.display.reset);
    await tester.pumpWidget(BloatApp(initialBackend: PreviewBackend()));
    await tester.pumpAndSettle();
    final chats = find.byKey(const ValueKey('mobile-tab-Chats'));
    final tab = tester.getRect(chats);
    expect(find.byType(PhoneSpacesDrawer), findsOneWidget);
    tester.view.displayFeatures = [fold(DisplayFeatureState.postureFlat)];
    await tester.pumpAndSettle();
    expect(tester.getRect(chats), tab);
    expect(find.byType(PhoneSpacesDrawer), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets(
    'an app-wide dialog opens on the larger side of a half-open flip phone',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(412, 919);
      tester.view.viewPadding = const FakeViewPadding(top: 40, bottom: 24);
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      tester.view.displayFeatures = [
        fold(DisplayFeatureState.postureHalfOpened),
      ];
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        const BloatApplication(home: SizedBox.expand(key: ValueKey('app'))),
      );
      const panel = SizedBox(key: ValueKey('panel'), width: 200, height: 90);
      unawaited(
        showBloatDialog<void>(
          context: tester.element(find.byKey(const ValueKey('app'))),
          builder: (_) => const BloatDialog(content: panel),
        ),
      );
      await tester.pumpAndSettle();
      final rect = tester.getRect(find.byWidget(panel));
      expect(rect.height, 90);
      expect(rect.bottom, lessThan(459));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  test('the mobile helper follows the platform override', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    expect(mobilePlatform, isTrue);
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(mobilePlatform, isFalse);
  });
}
