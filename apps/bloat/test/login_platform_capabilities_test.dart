import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/features/auth/login_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fold_layout/fold_layout.dart';

import 'support/glass_finders.dart';

Future<void> _show(
  WidgetTester tester, {
  required Future<bool> Function() browserAvailable,
  Size size = const Size(1100, 1000),
  ValueNotifier<FoldLayout>? duo,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    BloatApplication(
      builder: duo == null
          ? null
          : (_, child) => FoldLayoutScope(source: duo, child: child!),
      home: LoginScreen(
        signIn: ({
          required homeserver,
          required username,
          required password,
        }) async => throw StateError('Unused'),
        onSignedIn: (_) {},
        browserAvailable: browserAvailable,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'Duo sign-in stays centered through rotation and keeps the entered username when folded',
    (tester) async {
      const portrait = Size(669, 951);
      final geometry = ValueNotifier(FoldLayout.empty);
      addTearDown(geometry.dispose);
      tester.view.viewPadding = const FakeViewPadding(right: 84, bottom: 34);
      addTearDown(tester.view.resetViewPadding);
      await _show(
        tester,
        browserAvailable: () async => true,
        size: portrait,
        duo: geometry,
      );
      final form = find.byType(Form);
      expect(tester.getCenter(form), portrait.center(Offset.zero));
      final username = find.widgetWithText(
        BloatTextFormField,
        'Username or Matrix ID',
      );
      await tester.enterText(username, 'alice');
      final wide = portrait.flipped;
      tester.view.physicalSize = wide;
      geometry.value = FoldLayout(
        viewSize: wide,
        supportsReservedRegions: true,
        barEdge: FoldBarEdge.right,
        occlusions: const [Rect.fromLTWH(852, 8, 82, 115)],
      );
      await tester.pumpAndSettle();
      expect(tester.getCenter(form), wide.center(Offset.zero));
      final fold = Rect.fromLTRB(470, 0, 480, wide.height);
      geometry.value = FoldLayout(
        viewSize: wide,
        supportsReservedRegions: true,
        divisions: [fold],
      );
      await tester.pumpAndSettle();
      expect(tester.getRect(form).right, lessThanOrEqualTo(fold.left));
      expect(find.text('alice'), findsOneWidget);
      expect(find.text('Continue in browser').hitTestable(), findsOneWidget);
      geometry.value = FoldLayout(
        viewSize: wide,
        supportsReservedRegions: true,
        occlusions: [Offset.zero & wide],
      );
      await tester.pumpAndSettle();
      expect(find.text('Sign in').hitTestable(), findsNothing);
      geometry.value = FoldLayout.empty;
      await tester.pumpAndSettle();
      expect(find.text('alice'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets('iOS offers system browser sign-in', (tester) async {
    await _show(tester, browserAvailable: () async => false);
    expect(find.text('Continue in browser'), findsOneWidget);
    expect(find.text('Username or Matrix ID'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
    'Linux without the installed desktop entry offers password login and explains why',
    (tester) async {
      await _show(tester, browserAvailable: () async => false);
      expect(find.text('Continue in browser'), findsNothing);
      expect(findGlassTooltip('Advanced browser settings'), findsNothing);
      expect(
        find.text('Install Bloat for this desktop to enable browser sign-in.'),
        findsOneWidget,
      );
      expect(find.byType(BloatTextFormField), findsNWidgets(3));
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'Linux offers browser sign-in once the desktop routes its callback',
    (tester) async {
      await _show(tester, browserAvailable: () async => true);
      expect(find.text('Continue in browser'), findsOneWidget);
      expect(findGlassTooltip('Advanced browser settings'), findsOneWidget);
      expect(find.text('Username or Matrix ID'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'both sign-in actions fit in a short window without scrolling',
    (tester) async {
      await _show(
        tester,
        browserAvailable: () async => true,
        size: const Size(375, 480),
      );
      final position = tester
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position;
      expect(position.maxScrollExtent, 0);
      expect(position.physics.shouldAcceptUserOffset(position), isFalse);
      expect(find.text('Sign in').hitTestable(), findsOneWidget);
      expect(find.text('Continue in browser').hitTestable(), findsOneWidget);
      expect(find.text('Registered OAuth client ID (optional)'), findsNothing);
      await tester.tap(findGlassTooltip('Advanced browser settings'));
      await tester.pumpAndSettle();
      final clientId = find.widgetWithText(
        BloatTextField,
        'Registered OAuth client ID (optional)',
      );
      expect(clientId, findsOneWidget);
      await tester.enterText(clientId, 'example-client');
      await tester.tap(findGlassTooltip('Advanced browser settings'));
      await tester.pumpAndSettle();
      expect(clientId, findsNothing);
      await tester.tap(findGlassTooltip('Advanced browser settings'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<BloatTextField>(clientId).controller!.text,
        'example-client',
      );
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );

  testWidgets(
    'the keyboard leaves both sign-in actions reachable on a short phone',
    (tester) async {
      await _show(
        tester,
        browserAvailable: () async => true,
        size: const Size(320, 480),
      );
      tester.view.viewInsets = const FakeViewPadding(bottom: 240);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpAndSettle();
      final position = tester
          .state<ScrollableState>(find.byType(Scrollable).first)
          .position;
      expect(position.maxScrollExtent, greaterThan(0));
      expect(position.physics.shouldAcceptUserOffset(position), isTrue);
      await tester.ensureVisible(find.text('Continue in browser'));
      await tester.pumpAndSettle();
      expect(find.text('Continue in browser').hitTestable(), findsOneWidget);
      expect(find.text('Sign in').hitTestable(), findsOneWidget);
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      expect(position.maxScrollExtent, 0);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets('large text and validation errors remain reachable', (
    tester,
  ) async {
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await _show(
      tester,
      browserAvailable: () async => true,
      size: const Size(320, 480),
    );
    final submit = find.text('Sign in');
    await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pumpAndSettle();
    expect(find.text('Enter your username.'), findsOneWidget);
    expect(find.text('Enter your password.'), findsOneWidget);
    // Cupertino form validation schedules its accessibility announcement.
    await tester.pump(const Duration(seconds: 1));
    final browser = find.text('Continue in browser');
    await tester.ensureVisible(browser);
    await tester.pumpAndSettle();
    expect(browser.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('a failed Linux capability check keeps password login usable', (
    tester,
  ) async {
    await _show(
      tester,
      browserAvailable: () async => throw StateError('No desktop plugin'),
    );
    expect(find.text('Continue in browser'), findsNothing);
    expect(find.byType(BloatTextFormField), findsNWidgets(3));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
}
