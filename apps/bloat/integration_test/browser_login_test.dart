import 'dart:io';

import 'package:bloat/dev/fixture_credentials.dart';
import 'package:bloat/dev/fixture_store.dart';

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:desktop_services/desktop_services.dart' as os;
import 'package:path_provider/path_provider.dart';
import 'package:bloat/features/auth/login_screen.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/glass_finders.dart';

class ObservedBrowserAttempt extends BrowserLoginAttempt {
  ObservedBrowserAttempt({
    required super.vault,
    super.storageRoot,
    required this.failed,
  });
  final void Function(String) failed;
  @override
  Future<NativeBackend> start({
    required String homeserver,
    String? clientId,
    bool privateBrowser = false,
  }) async {
    try {
      return await super.start(
        homeserver: homeserver,
        clientId: clientId,
        privateBrowser: privateBrowser,
      );
    } catch (error) {
      failed(
        error is ChatFailure ? error.message : error.runtimeType.toString(),
      );
      rethrow;
    }
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'Bloat browser login cancels and signs in through the native browser',
    (tester) async {
      final env = Platform.environment;
      final server = env['BLOAT_OAUTH_SERVER'];
      final run = env['BLOAT_OAUTH_RUN'];
      if (server == null ||
          !validFixtureServer(server) ||
          run == null ||
          !validFixtureRun(run)) {
        throw StateError(
          'Use tool/test_bloat_browser.dart with the disposable OAuth fixture.',
        );
      }
      final vault = SessionVault(namespace: 'bloat.oauth.integration.$run');
      final root = Directory(
        await FixtureStore.browser.prepare(
          await getApplicationSupportDirectory(),
          run,
        ),
      );
      String? lastFailure;
      NativeBackend? backend;
      Future<void> Function()? closeController;
      try {
        await tester.pumpWidget(
          BloatApp(
            restoreSession: () async => null,
            browserAttempt: () => ObservedBrowserAttempt(
              failed: (message) => lastFailure = message,
              vault: vault,
              storageRoot: root.path,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(LoginScreen), findsOneWidget);
        await const os.DesktopServices().window.show();
        final serverField = find.widgetWithText(
          BloatTextFormField,
          'Homeserver',
        );
        await tester.enterText(serverField, server);
        await tester.tap(findGlassTooltip('Advanced browser settings'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.widgetWithText(
            BloatTextField,
            'Registered OAuth client ID (optional)',
          ),
          env['BLOAT_OAUTH_CLIENT']!,
        );
        await tester.tap(find.text('Continue in browser'));
        await tester.pump(const Duration(seconds: 1));
        expect(
          find.text('Cancel browser sign-in'),
          findsOneWidget,
          reason:
              lastFailure ?? 'The browser attempt should remain cancellable.',
        );
        await tester.tap(find.text('Cancel browser sign-in'));
        // The cancelled attempt releases its SDK state before the button is
        // enabled again; a tap before that is ignored.
        final enabled = DateTime.now().add(const Duration(seconds: 30));
        while (tester
                    .widget<BloatButton>(
                      find.ancestor(
                        of: find.text('Continue in browser'),
                        matching: find.byType(BloatButton),
                      ),
                    )
                    .onPressed ==
                null &&
            DateTime.now().isBefore(enabled)) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(await vault.read(), isNull);
        expect(find.byType(LoginScreen), findsOneWidget);
        debugPrint('BLOAT_BROWSER_UI_READY');
        await tester.tap(find.text('Continue in browser'));
        final deadline = DateTime.now().add(const Duration(seconds: 100));
        while (find.byType(DesktopShell).evaluate().isEmpty &&
            DateTime.now().isBefore(deadline)) {
          await tester.pump(const Duration(milliseconds: 200));
        }
        expect(
          find.byType(DesktopShell),
          findsOneWidget,
          reason: lastFailure ?? 'Browser sign-in did not complete.',
        );
        final shell = tester.widget<DesktopShell>(find.byType(DesktopShell));
        closeController = shell.controller.dispose;
        final saved = await vault.read();
        expect(saved?.userId, '@alice:bloat.oauth');
        // A fresh SDK owner proves the account record is usable, with the same
        // encrypted store and isolated Keychain namespace as the real UI.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
        await closeController();
        backend = await NativeBackend.restore(
          vault: vault,
          storageRoot: root.path,
        );
        expect(backend?.userId, '@alice:bloat.oauth');
      } finally {
        await closeController?.call();
        await backend?.shutdown();
        await vault.delete();
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
