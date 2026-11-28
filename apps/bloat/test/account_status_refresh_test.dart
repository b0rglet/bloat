import 'dart:async';

import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/notification_coordinator.dart';
import 'package:bloat/features/account/account_panel.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show ControlledBackend;
import 'notification_coordinator_test.dart' show TestDesktop;
import 'support/generic_platform.dart';

const _genericFailure =
    'Could not complete this action. Check your connection and try again.';
final _nativeFailure = PlatformException(
  code: 'private-native-code',
  message: 'private-native-detail',
);

class _Account extends ControlledBackend implements AccountBackend {
  _Account(String device)
    : security = SecurityInfo(
        deviceId: device,
        verified: true,
        recovery: 'disabled',
        backup: 'unknown',
        hasIdentity: true,
      );

  final SecurityInfo security;
  Future<SecurityInfo>? securityReply;
  Object? securityFailure;

  @override
  final ValueNotifier<String?> accountWarning = ValueNotifier<String?>(null);

  @override
  Future<SecurityInfo> securityStatus() async {
    if (securityFailure case final error?) throw error;
    return await (securityReply ?? Future.value(security));
  }

  @override
  Future<void> recoverKeys(String key) => throw UnimplementedError();
  @override
  Future<String> enableRecovery() => throw UnimplementedError();
  @override
  Future<VerificationSession> requestVerification() =>
      throw UnimplementedError();
}

class _Desktop extends TestDesktop {
  Future<DesktopStatus>? reply;
  Object? failure;
  int requests = 0;

  @override
  Future<DesktopStatus> status() async {
    requests++;
    if (failure case final error?) throw error;
    return await (reply ?? Future.value(current));
  }
}

class _Fixture {
  _Fixture(String device) : backend = _Account(device) {
    controller = ChatController(backend);
    notifications = NotificationCoordinator(controller, desktop: desktop);
  }

  final _Account backend;
  final desktop = _Desktop();
  late final ChatController controller;
  late final NotificationCoordinator notifications;

  Future<void> show(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1000, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(() async {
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
  }
}

Finder get _refresh => find.byWidgetPredicate(
  (widget) =>
      widget is BloatIconButton && widget.tooltip == 'Refresh security status',
);

void _expectSecurity(String device) {
  expect(find.text('Device $device'), findsOneWidget);
  expect(find.text('This device is verified'), findsOneWidget);
  expect(find.text('Set up recovery'), findsOneWidget);
  expect(find.text('Checking this device…'), findsNothing);
}

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'notification failure preserves security and permits refresh retry',
    (tester) async {
      final fixture = _Fixture('SECURE')..desktop.failure = _nativeFailure;
      await fixture.show(tester);
      _expectSecurity('SECURE');
      expect(find.text(_genericFailure), findsOneWidget);
      expect(find.textContaining('private-native'), findsNothing);
      expect(tester.widget<BloatIconButton>(_refresh).onPressed, isNotNull);
      expect(tester.takeException(), isNull);

      fixture.desktop.failure = null;
      final pending = Completer<DesktopStatus>();
      fixture.desktop.reply = pending.future;
      await tester.ensureVisible(_refresh);
      await tester.tap(_refresh);
      await tester.pump();
      _expectSecurity('SECURE');
      expect(tester.widget<BloatIconButton>(_refresh).onPressed, isNull);
      pending.complete(fixture.desktop.current);
      await tester.pumpAndSettle();
      _expectSecurity('SECURE');
      expect(find.text(_genericFailure), findsNothing);
      expect(tester.widget<BloatIconButton>(_refresh).onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'security is usable while notification status is still pending',
    (tester) async {
      final fixture = _Fixture('READY');
      final pending = Completer<DesktopStatus>();
      fixture.desktop.reply = pending.future;
      await fixture.show(tester);
      expect(fixture.desktop.requests, 1);
      _expectSecurity('READY');
      pending.completeError(_nativeFailure);
      await tester.pumpAndSettle();
      _expectSecurity('READY');
      expect(find.text(_genericFailure), findsOneWidget);
      expect(find.textContaining('private-native'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  for (final notificationsFail in [false, true]) {
    genericTestWidgets(
      'security failure still refreshes notifications when they ${notificationsFail ? 'fail' : 'succeed'}',
      (tester) async {
        final fixture = _Fixture('FAILED')
          ..backend.securityFailure = const ChatFailure(
            'Security is unavailable.',
          )
          ..desktop.current = const DesktopStatus(
            permission: 'denied',
            preferences: NotificationPreferences(enabled: true, previews: true),
          )
          ..desktop.failure = notificationsFail ? _nativeFailure : null;
        await fixture.show(tester);
        expect(fixture.desktop.requests, 1);
        expect(find.text('Security is unavailable.'), findsOneWidget);
        expect(find.text(_genericFailure), findsNothing);
        if (!notificationsFail) {
          for (final title in [
            'Enable notifications',
            'Show names and message previews',
          ]) {
            final toggle = find.ancestor(
              of: find.text(title),
              matching: find.byType(BloatSwitchTile),
            );
            expect(tester.widget<BloatSwitchTile>(toggle).value, isTrue);
          }
          expect(find.text('Open notification settings'), findsOneWidget);
        }
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final fail in [false, true]) {
    genericTestWidgets(
      'replaced account ignores late notification ${fail ? 'failure' : 'success'}',
      (tester) async {
        final first = _Fixture('FIRST');
        final pending = Completer<DesktopStatus>();
        first.desktop.reply = pending.future;
        await first.show(tester);
        expect(first.desktop.requests, 1);
        final second = _Fixture('SECOND');
        await second.show(tester);
        _expectSecurity('SECOND');
        if (fail) {
          pending.completeError(_nativeFailure);
        } else {
          pending.complete(first.desktop.current);
        }
        await tester.pumpAndSettle();
        _expectSecurity('SECOND');
        expect(find.text('Device FIRST'), findsNothing);
        expect(find.text(_genericFailure), findsNothing);
        expect(second.desktop.requests, 1);
        expect(tester.takeException(), isNull);
      },
    );
  }

  genericTestWidgets('disposed account does not start another status request', (
    tester,
  ) async {
    final first = _Fixture('OLD');
    final pending = Completer<SecurityInfo>();
    first.backend.securityReply = pending.future;
    await first.show(tester);
    final second = _Fixture('CURRENT');
    await second.show(tester);
    pending.complete(first.backend.security);
    await tester.pumpAndSettle();
    _expectSecurity('CURRENT');
    expect(first.desktop.requests, 0);
    expect(second.desktop.requests, 1);
    expect(tester.takeException(), isNull);
  });
}
