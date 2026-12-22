import 'dart:async';
import 'dart:convert';

import 'package:bloat/app/beta_notice.dart';
import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/connected_account.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/features/auth/login_screen.dart';
import 'package:bloat/platform/app_preferences.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/secure_storage.dart';
import 'workspace_controller_test.dart' show WorkspaceTestBackend;

void main() {
  String? saved;
  final store = AppPreferencesStore(
    storage: CallbackSecureAppStorage((method, key, value) async {
      if (method == 'read') return saved;
      saved = value;
      return null;
    }),
  );
  setUp(() => saved = null);

  Future<void> launch(WidgetTester tester) async {
    await tester.pumpWidget(
      BloatApp(
        key: UniqueKey(),
        showBetaNotice: true,
        preferencesStore: store,
        loadAccounts: () async => [],
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'startup warning repeats until the user explicitly hides it',
    (tester) async {
      final old = const AppPreferences(sidebarWidth: 302).toJson()
        ..remove('hideBetaNotice');
      saved = jsonEncode(old);
      await launch(tester);
      expect(find.text('Bloat is in beta'), findsOneWidget);
      expect(find.textContaining('different app ID'), findsOneWidget);
      expect(find.textContaining('data folder'), findsOneWidget);
      expect(find.textContaining('Matrix recovery key'), findsOneWidget);
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
      expect(find.byType(BetaNoticeDialog), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(BetaNoticeDialog), findsNothing);
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(saved, jsonEncode(old));

      await launch(tester);
      await tester.tap(find.text('Don’t show again'));
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 250));
      final preferences = (await store.read())!;
      expect(preferences.hideBetaNotice, isTrue);
      expect(preferences.sidebarWidth, 302);
      await store.write(preferences.copyWith(grouped: false));
      await launch(tester);
      expect(find.byType(BetaNoticeDialog), findsNothing);
      expect(find.byType(LoginScreen), findsOneWidget);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );

  testWidgets(
    'restoring a legacy account preserves layout and covers chat until Continue',
    (tester) async {
      final restored = Completer<WorkspaceTestBackend>();
      final backend = WorkspaceTestBackend(
        const WorkspaceSnapshot(usernameWidth: 210),
      );
      final id = 'a' * 32;
      await tester.pumpWidget(
        BloatApp(
          showBetaNotice: true,
          preferencesStore: store,
          loadAccounts: () async => [
            AccountRestoreRequest(
              id: id,
              userId: backend.userId,
              restore: () => restored.future,
            ),
          ],
        ),
      );
      await tester.pump();
      expect(saved, isNull);
      restored.complete(backend);
      await tester.pumpAndSettle();
      final chat = tester.widget<DesktopShell>(find.byType(DesktopShell));
      expect(chat.controller.conversationObscured.value, isTrue);
      expect(find.byType(BetaNoticeDialog), findsOneWidget);
      await tester.tap(find.text('Don’t show again'));
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 250));
      expect(chat.controller.conversationObscured.value, isFalse);
      final preferences = (await store.read())!;
      expect(preferences.usernameWidth, 210);
      expect(preferences.selectedAccountId, id);
      expect(preferences.hideBetaNotice, isTrue);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets(
    'the beta notice can be dismissed on a narrow phone',
    (tester) async {
      tester.view.physicalSize = const Size(320, 480);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await launch(tester);
      expect(find.byType(BetaNoticeDialog), findsOneWidget);
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(find.byType(BetaNoticeDialog), findsNothing);
      expect(find.byType(LoginScreen), findsOneWidget);
      expect(saved, isNull);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );
}
