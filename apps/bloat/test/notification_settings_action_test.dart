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
import 'support/generic_platform.dart';

const _buttonLabel = 'Open notification settings';
const _failureMessage =
    'Could not open notification settings. Open your system notification settings manually.';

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
  int permissionRequests = 0;
  @override
  Future<DesktopStatus> requestNotifications() async {
    permissionRequests++;
    return current = DesktopStatus(
      permission: 'authorized',
      alerts: true,
      preferences: current.preferences,
    );
  }

  @override
  Future<DesktopStatus> savePreferences(NotificationPreferences value) async =>
      current = DesktopStatus(
        permission: current.permission,
        alerts: current.alerts,
        preferences: value,
      );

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

Future<_SettingsDesktop> _showPanel(
  WidgetTester tester, {
  String permission = 'denied',
  bool enabled = true,
}) async {
  tester.view.physicalSize = const Size(1000, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final backend = _SettingsBackend();
  final controller = ChatController(backend);
  final desktop = _SettingsDesktop()
    ..current = DesktopStatus(
      permission: permission,
      preferences: NotificationPreferences(enabled: enabled),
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
  useGenericPlatform();
  genericTestWidgets(
    'first opt-in asks macOS and enables delivery for the account',
    (tester) async {
      final desktop = await _showPanel(
        tester,
        permission: 'notDetermined',
        enabled: false,
      );
      final toggle = tester.widget<BloatSwitchTile>(
        find.widgetWithText(BloatSwitchTile, 'Enable notifications'),
      );
      expect(toggle.value, isFalse);
      toggle.onChanged!(true);
      await tester.pumpAndSettle();
      expect(desktop.permissionRequests, 1);
      expect(desktop.current.preferences.enabled, isTrue);
      expect(desktop.current.authorized, isTrue);
      expect(find.text('Request notification permission'), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  genericTestWidgets(
    'an enabled account on a new device can request system permission directly',
    (tester) async {
      final desktop = await _showPanel(tester, permission: 'notDetermined');
      final action = find.text('Request notification permission');
      expect(desktop.permissionRequests, 0);
      expect(find.text(_buttonLabel), findsNothing);
      await tester.ensureVisible(action);
      await tester.tap(action);
      await tester.pumpAndSettle();
      expect(desktop.permissionRequests, 1);
      expect(desktop.requests, 0);
      expect(desktop.current.preferences.enabled, isTrue);
      expect(action, findsNothing);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  genericTestWidgets(
    'Linux explains a missing service without offering desktop settings',
    (tester) async {
      await _showPanel(tester, permission: 'unsupported');
      expect(
        find.text('Desktop notifications are unavailable in this session.'),
        findsOneWidget,
      );
      expect(find.text(_buttonLabel), findsNothing);
      expect(find.text('Unread count on app icon'), findsOneWidget);
      expect(
        find.text('Shown by docks and task bars that support unread counts'),
        findsOneWidget,
      );
      expect(find.text('Enable notifications'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant({TargetPlatform.linux}),
  );

  genericTestWidgets(
    'Linux offers the desktop notification settings while delivering',
    (tester) async {
      final desktop = await _showPanel(tester, permission: 'authorized');
      expect(
        find.text(
          'Your desktop controls banners, the lock screen and Do Not Disturb.',
        ),
        findsOneWidget,
      );
      await tester.ensureVisible(find.text(_buttonLabel));
      await tester.tap(find.text(_buttonLabel));
      await tester.pumpAndSettle();
      expect(desktop.requests, 1);
      expect(find.text(_failureMessage), findsNothing);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant({TargetPlatform.linux}),
  );

  genericTestWidgets(
    'Linux hides desktop notification settings while notifications are off',
    (tester) async {
      await _showPanel(tester, permission: 'authorized', enabled: false);
      expect(find.text(_buttonLabel), findsNothing);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant({TargetPlatform.linux}),
  );

  genericTestWidgets(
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

  genericTestWidgets(
    'settings request rejects duplicate clicks until it finishes',
    (tester) async {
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
    },
  );

  for (final fail in [false, true]) {
    genericTestWidgets(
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
