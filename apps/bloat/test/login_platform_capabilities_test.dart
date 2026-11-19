import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/features/auth/login_screen.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'Linux offers password login with an honest browser capability explanation',
    (tester) async {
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
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Continue in browser'), findsNothing);
      expect(find.text('Advanced browser settings'), findsNothing);
      expect(
        find.textContaining('Browser sign-in is not yet available'),
        findsOneWidget,
      );
      expect(find.byType(BloatTextFormField), findsNWidgets(3));
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );
}
