import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/features/auth/login_screen.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _show(
  WidgetTester tester, {
  required Future<bool> Function() browserAvailable,
}) async {
  tester.view.physicalSize = const Size(1100, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    BloatApplication(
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
  testWidgets('iOS offers system browser sign-in', (tester) async {
    await _show(tester, browserAvailable: () async => false);
    expect(find.text('Continue in browser'), findsOneWidget);
    expect(find.text('Or use your password'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
    'Linux without the installed desktop entry offers password login and explains why',
    (tester) async {
      await _show(tester, browserAvailable: () async => false);
      expect(find.text('Continue in browser'), findsNothing);
      expect(find.text('Advanced browser settings'), findsNothing);
      expect(
        find.text(
          'Sign in with your password. Browser sign-in becomes available once Bloat is installed for this desktop.',
        ),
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
      expect(find.text('Advanced browser settings'), findsOneWidget);
      expect(find.text('Or use your password'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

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
