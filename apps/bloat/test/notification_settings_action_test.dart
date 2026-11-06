import 'dart:async';

import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/notification_coordinator.dart';
import 'package:bloat/features/account/account_panel.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show ControlledBackend;
import 'device_verification_notice_test.dart' show status;
import 'notification_coordinator_test.dart' show TestDesktop;

const _buttonLabel = 'Open macOS notification settings';
const _failureMessage =
    'Could not open macOS notification settings. Open System Settings → Notifications manually.';

class _SettingsBackend extends ControlledBackend implements AccountBackend {
  @override
  final ValueNotifier<String?> accountWarning = ValueNotifier<String?>(null);
  @override
  Future<SecurityInfo> securityStatus() async => status(true);
  @override
  Future<void> recoverKeys(String key) async => throw UnimplementedError();
  @override
  Future<String> enableRecovery() async => throw UnimplementedError();
  @override
  Future<VerificationSession> requestVerification() async =>
      throw UnimplementedError();
}

class _SettingsDesktop extends TestDesktop {
  int requests = 0;
  Completer<void>? gate;
  Object? failure;

  @override
  Future<T?> invoke<T>(String method, [Map<String, dynamic>? args]) async {
    if (method != 'notificationSettings') return super.invoke<T>(method, args);
    requests++;
    await gate?.future;
    if (failure case final error?) throw error;
    return null;
  }
}

Future<_SettingsDesktop> _showPanel(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1000, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final backend = _SettingsBackend();
  final controller = ChatController(backend);
  final desktop = _SettingsDesktop()
    ..current = const DesktopStatus(
      permission: 'denied',
      preferences: NotificationPreferences(enabled: true),
    );
  final notifications = NotificationCoordinator(controller, desktop: desktop);
  addTearDown(() async {
    desktop.failure = null;
    final gate = desktop.gate;
    if (gate != null && !gate.isCompleted) gate.complete();
    await tester.pumpWidget(const SizedBox.shrink());
    await notifications.dispose();
    await controller.dispose();
    await desktop.eventStream.close();
    backend.accountWarning.dispose();
  });
  await tester.pumpWidget(
    BloatApplication(
      home: AccountPanel(backend: backend, notifications: notifications),
    ),
  );
  await tester.pumpAndSettle();
  return desktop;
}

BloatTextButton _button(WidgetTester tester) => tester.widget<BloatTextButton>(
  find.ancestor(
    of: find.text(_buttonLabel),
    matching: find.byType(BloatTextButton),
  ),
);

void main() {
  testWidgets(
    'settings failure is explained without leaking platform details and can be retried',
    (tester) async {
      final desktop = await _showPanel(tester)
        ..failure = PlatformException(
          code: 'synthetic-platform-failure',
          message: 'Private fixture diagnostic',
        );
      final errors = <Object>[];
      runZonedGuarded(
        _button(tester).onPressed!,
        (error, _) => errors.add(error),
      );
      await tester.pumpAndSettle();
      expect(desktop.requests, 1);
      expect(errors, isEmpty);
      expect(find.text(_failureMessage), findsOneWidget);
      expect(find.textContaining('Private fixture diagnostic'), findsNothing);
      expect(find.textContaining('synthetic-platform-failure'), findsNothing);
      expect(_button(tester).onPressed, isNotNull);

      desktop.failure = null;
      await tester.ensureVisible(find.text(_buttonLabel));
      await tester.tap(find.text(_buttonLabel));
      await tester.pumpAndSettle();
      expect(desktop.requests, 2);
      expect(find.text(_failureMessage), findsNothing);
      expect(_button(tester).onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('settings request rejects duplicate clicks until it finishes', (
    tester,
  ) async {
    final desktop = await _showPanel(tester)
      ..gate = Completer<void>();
    final press = _button(tester).onPressed!;
    press();
    press(); // The same rendered callback can run before the busy rebuild.
    expect(desktop.requests, 1);
    await tester.pump();
    expect(_button(tester).onPressed, isNull);
    desktop.gate!.complete();
    await tester.pumpAndSettle();
    expect(_button(tester).onPressed, isNotNull);
    expect(find.text(_failureMessage), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final fail in [false, true]) {
    testWidgets(
      'settings ${fail ? 'failure' : 'success'} after panel disposal is safe',
      (tester) async {
        final desktop = await _showPanel(tester)
          ..gate = Completer<void>()
          ..failure = fail
              ? PlatformException(code: 'synthetic-late-failure')
              : null;
        final errors = <Object>[];
        runZonedGuarded(
          _button(tester).onPressed!,
          (error, _) => errors.add(error),
        );
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        desktop.gate!.complete();
        await tester.pumpAndSettle();
        expect(desktop.requests, 1);
        expect(errors, isEmpty);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
