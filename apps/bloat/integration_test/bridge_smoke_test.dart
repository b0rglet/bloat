import 'dart:io';

import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:integration_test/integration_test.dart';
import 'package:bloat_matrix/bloat_matrix.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:bloat/app/native_app.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/auth/login_screen.dart';
import 'package:desktop_services/desktop_services.dart' as os;
import 'package:desktop_services/testing.dart' as os_test;
import 'package:cupertino_ui/cupertino_ui.dart';

@pragma('vm:entry-point')
Future<void> desktopCredentialsProbe() async {
  WidgetsFlutterBinding.ensureInitialized();
  debugPrint('Inline fixture Dart: started');
  const relay = MethodChannel('dev.slopbot.bloat/credentials_probe');
  final username = TextEditingController(), password = TextEditingController();
  final outside = FocusNode();
  final controller = os.DesktopCredentialFieldsController();
  var passed = false;
  var stage = 'create';
  String? failureType;
  try {
    runApp(
      CupertinoApp(
        home: CupertinoPageScaffold(
          child: Center(
            child: SizedBox(
              width: 340,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CupertinoTextField(focusNode: outside),
                  os.DesktopCredentialFields(
                    controller: controller,
                    usernameController: username,
                    passwordController: password,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    var ready = false;
    for (var attempt = 0; attempt < 100 && !ready; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      try {
        await controller.read();
        ready = true;
      } on os.DesktopException {
        // Creation is asynchronous; never touches Passwords or a real account.
      }
    }
    if (!ready) throw StateError('Native credentials view did not initialize.');
    debugPrint('Inline fixture Dart: created');
    stage = 'attach';
    var attached = false;
    for (var attempt = 0; attempt < 100 && !attached; attempt++) {
      attached = await relay.invokeMethod<bool>('isAttached') == true;
      if (!attached) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
    if (!attached) {
      debugDumpLayerTree();
      throw StateError('Native credential controls did not attach.');
    }
    debugPrint('Inline fixture Dart: attached');
    await relay.invokeMethod<bool>('lifecycle', {'state': 'resumed'});
    stage = 'focus-flutter';
    outside.requestFocus();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    stage = 'focus-native';
    final seeded = await relay.invokeMethod<bool>('seedAndFocus');
    if (seeded != true) {
      throw StateError('Native credential controls were absent.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    if (await relay.invokeMethod<bool>('checkFocus') != true) {
      throw StateError('Native credential editing did not start.');
    }
    stage = 'authentication-inactive';
    await relay.invokeMethod<bool>('lifecycle', {'state': 'inactive'});
    await Future<void>.delayed(const Duration(milliseconds: 100));
    if (FocusManager.instance.primaryFocus != FocusManager.instance.rootScope) {
      throw StateError('The fixture did not suspend Flutter focus.');
    }
    if (await relay.invokeMethod<bool>('checkFocus') != true) {
      throw StateError('Inactive authentication interrupted native editing.');
    }
    stage = 'authentication-resumed';
    await relay.invokeMethod<bool>('lifecycle', {'state': 'resumed'});
    await Future<void>.delayed(const Duration(milliseconds: 100));
    if (await relay.invokeMethod<bool>('checkFocus') != true) {
      throw StateError('Authentication return lost native editing.');
    }
    debugPrint(
      'Inline fixture Dart: authentication lifecycle preserved editing',
    );
    // The native fixture changed both fields without sending any change event.
    stage = 'read';
    final snapshot = await controller.read();
    final valuesMatch =
        snapshot.username == 'native-fixture-user' &&
        snapshot.password == 'native-fixture-password' &&
        username.text == snapshot.username &&
        password.text == snapshot.password;
    if (!valuesMatch) throw StateError('Native credential snapshot differed.');
    runApp(const SizedBox());
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final disposed = await relay.invokeMethod<bool>('checkDisposed');
    if (disposed != true) {
      throw StateError('Native credentials were not cleared.');
    }
    stage = 'disposed';
    await relay.invokeMethod<void>('resizeLogin');
    for (final contrast in [false, true]) {
      stage = contrast ? 'login-high-contrast-hits' : 'login-hits';
      runApp(
        BloatApplication(
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(highContrast: contrast),
              child: LoginScreen(
                signIn: ({
                  required homeserver,
                  required username,
                  required password,
                }) async => throw const ChatFailure('Fixture sign-in stopped.'),
                onSignedIn: (_) =>
                    throw StateError('No real sign-in is allowed.'),
              ),
            ),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      var hits = false;
      for (var attempt = 0; attempt < 50 && !hits; attempt++) {
        hits = await relay.invokeMethod<bool>('checkLoginHits') == true;
        if (!hits) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }
      if (!hits) throw StateError('Native login fields cannot receive clicks.');
      debugPrint('Inline fixture Dart: $stage passed');
    }
    stage = 'complete';
    passed = true;
  } catch (error) {
    // Native exits after done; retain the type and stage without field values
    // or arbitrary platform error details that could disappear on process exit.
    failureType = error.runtimeType.toString();
    rethrow;
  } finally {
    controller.dispose();
    outside.dispose();
    username.dispose();
    password.dispose();
    await relay.invokeMethod<void>('done', {
      'passed': passed,
      'stage': stage,
      'failureType': failureType,
    });
  }
}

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
    'native notification support can be inspected without requesting permission',
    (tester) async {
      if (Platform.isWindows && !kReleaseMode) {
        // The development runner leaves the installed app's toast and URL
        // registrations alone. A missing plugin would report all flags false.
        final capabilities = await const os.DesktopServices().capabilities();
        expect(capabilities.window, isTrue);
        expect(capabilities.notifications, isFalse);
        expect(capabilities.authentication, isFalse);
      } else {
        final status = await const DesktopServices().status();
        expect(
          status.permission,
          isIn([
            'authorized',
            'denied',
            'notDetermined',
            'provisional',
            'unknown',
            // A Linux session without a notification daemon has no permission
            // state; Bloat presents it as unavailable, not as denied.
            if (Platform.isLinux) 'unsupported',
          ]),
        );
      }
      // Cancelling with no pending attempt must work even without a URL handler.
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
    await SessionVault(namespace: 'bloat.bridge-smoke.${secureRandomHex(16)}')
        .checkAvailable();
  });
}
