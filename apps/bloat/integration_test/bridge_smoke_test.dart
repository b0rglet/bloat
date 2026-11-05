import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:integration_test/integration_test.dart';
import 'package:bloat_matrix/bloat_matrix.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:desktop_services/desktop_services.dart' as os;
import 'package:desktop_services/testing.dart' as os_test;
import 'package:flutter/widgets.dart';

@pragma('vm:entry-point')
Future<void> desktopEngineIdle() async {
  WidgetsFlutterBinding.ensureInitialized();
  await MatrixSdk.initialize();
  const platform = os.DesktopServices();
  const relay = MethodChannel('dev.slopbot.bloat/engine_probe');
  relay.setMethodCallHandler((call) async {
    if (call.method != 'verifyPrimary') throw MissingPluginException();
    final ownsNotifications = (await platform.capabilities()).notifications;
    await platform.dispose();
    return ownsNotifications;
  });
  await relay.invokeMethod<void>('primaryReady', {
    'notifications': (await platform.capabilities()).notifications,
  });
}

@pragma('vm:entry-point')
Future<void> desktopEngineProbe() async {
  WidgetsFlutterBinding.ensureInitialized();
  const platform = os.DesktopServices();
  var passed = false;
  try {
    final capabilities = await platform.capabilities();
    var windowDenied = false,
        notificationDenied = false,
        closed = false,
        detached = false;
    try {
      await platform.window.show();
    } on os.DesktopException catch (e) {
      windowDenied = e.code == os.DesktopErrorCode.notReady;
    }
    try {
      await platform.notifications.post(
        const os.DesktopNotification(
          identifier: 'fixture',
          scope: 'fixture',
          target: 'fixture',
          marker: 'fixture',
          title: 'fixture',
          body: 'fixture',
        ),
      );
    } on os.DesktopException catch (e) {
      notificationDenied = e.code == os.DesktopErrorCode.notReady;
    }
    final subscription = platform.events.listen(
      (_) {},
      onDone: () {
        closed = true;
      },
    );
    final pending = const os_test.DesktopTestProbe()
        .pendingUntilDisposed()
        .then<bool>(
          (_) => false,
          onError: (Object error) =>
              error is PlatformException && error.code == 'cancelled',
        );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await platform.dispose();
    final cancelled = await pending;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    try {
      await platform.files.paste();
    } on os.DesktopException catch (e) {
      detached = e.code == os.DesktopErrorCode.notReady;
    }
    await subscription.cancel();
    passed =
        !capabilities.notifications &&
        !capabilities.window &&
        !capabilities.files &&
        !capabilities.authentication &&
        windowDenied &&
        notificationDenied &&
        closed &&
        cancelled &&
        detached;
  } finally {
    await const MethodChannel('dev.slopbot.bloat/engine_probe')
        .invokeMethod<void>('done', {'passed': passed});
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('missing private-test credentials can be deleted repeatedly', (
    tester,
  ) async {
    final vault = SessionVault(
      namespace: 'bloat.integration.probe.${secureRandomHex(8)}',
    );
    expect(await vault.read(), isNull);
    await vault.delete();
    await vault.delete();
    await vault.deleteArchivedStoreKey(secureRandomHex(16));
  });

  testWidgets(
    'native notification settings can be inspected without requesting permission',
    (tester) async {
      final status = await const DesktopServices().status();
      expect(
        status.permission,
        isIn([
          'authorized',
          'denied',
          'notDetermined',
          'provisional',
          'unknown',
        ]),
      );
      // This test deliberately neither requests authorization nor posts an alert.
      await const DesktopServices().invoke<void>('cancelAuthentication');
    },
  );

  testWidgets(
    'native attachment export rejects invalid input before showing a dialog',
    (tester) async {
      await expectLater(
        const DesktopServices().invoke<bool>('saveAttachment', {}),
        throwsA(
          isA<PlatformException>().having(
            (error) => error.code,
            'code',
            'attachment',
          ),
        ),
      );
    },
  );

  testWidgets(
    'the bundled Rust core responds through the asynchronous bridge',
    (tester) async {
      await NativeBackend.initialize();
      final version = await coreVersion();
      expect(version, startsWith('Bloat core '));
      expect(version, contains('Matrix SDK 0.19.1'));
    },
  );

  testWidgets(
    'typed native errors cross the bridge before any network request',
    (tester) async {
      await NativeBackend.initialize();
      await expectLater(
        ChatSession.login(
          homeserver: 'http://remote.invalid',
          username: 'probe',
          password: 'not-a-real-password',
          dataPath: 'unused',
          storeSecret: 'not-a-real-secret-but-long-enough-for-the-probe',
        ),
        throwsA(
          isA<CoreError>().having(
            (error) => error.kind,
            'kind',
            CoreErrorKind.invalidInput,
          ),
        ),
      );
    },
  );

  testWidgets('OS credential storage retains and removes a disposable probe', (
    tester,
  ) async {
    await const SessionVault().checkAvailable();
  });
}
