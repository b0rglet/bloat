import 'dart:async';

import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/notification_coordinator.dart';
import 'package:bloat/core/notification_router.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'notification_coordinator_test.dart'
    show NotificationTestBackend, TestDesktop;

class _DelayedDesktop extends TestDesktop {
  bool hold = false;
  final pending = <Completer<DesktopStatus>>[];
  @override
  Future<DesktopStatus> status() {
    if (!hold) return super.status();
    final reply = Completer<DesktopStatus>();
    pending.add(reply);
    return reply.future;
  }
}

DesktopStatus _status(bool focused) => DesktopStatus(
  permission: 'authorized',
  focused: focused,
  preferences: const NotificationPreferences(enabled: true),
);

void main() {
  for (final routed in [false, true]) {
    for (final focused in [false, true]) {
      test(
        '${routed ? 'account routing' : 'coordinator'} preserves newer focus=$focused over delayed status',
        () async {
          final backend = NotificationTestBackend();
          final controller = ChatController(backend);
          final desktop = _DelayedDesktop()..current = _status(!focused);
          final router = routed
              ? NotificationRouter(
                  desktop: desktop,
                  activateAccount: (_) async => true,
                  savePreferences: (_, _) async {},
                )
              : null;
          NotificationCoordinator? notifications;
          try {
            if (router != null) {
              router.setActive('account-a', userInitiated: false);
              notifications = await router.attach(
                'account-a',
                controller,
                preferences: const NotificationPreferences(enabled: true),
              );
            } else {
              notifications = NotificationCoordinator(
                controller,
                desktop: desktop,
              );
              await notifications.start();
            }
            controller.selection.value = firstRoom;
            controller.viewAtLiveEnd.value = true;
            desktop.hold = true;
            final refresh = notifications.refresh();
            expect(desktop.pending.length, 1);
            desktop.eventStream.add(DesktopFocusChanged(focused));
            desktop.pending.removeAt(0).complete(_status(!focused));
            await refresh;
            if (router != null) {
              // Re-emitting focus on account selection must use the latest
              // native event, even after an account's stale status completes.
              router.setActive(null, userInitiated: false);
              router.setActive('account-a', userInitiated: false);
            }
            backend.incoming.add(
              IncomingMessageNotification(
                roomId: firstRoom.id,
                eventId: r'$focus-race',
                roomName: 'Room',
                senderId: '@peer:test',
                senderName: 'Peer',
                timestamp: DateTime.now(),
              ),
            );
            if (focused) {
              // A message received while visibly focused must stay suppressed
              // if focus leaves before its coalescing timer would have fired.
              await Future<void>.delayed(const Duration(milliseconds: 20));
              desktop.eventStream.add(const DesktopFocusChanged(false));
            }
            await Future<void>.delayed(const Duration(milliseconds: 400));
            expect(desktop.delivered, focused ? isEmpty : hasLength(1));
          } finally {
            desktop.hold = false;
            for (final reply in desktop.pending) {
              reply.complete(_status(false));
            }
            await router?.dispose();
            if (router == null) await notifications?.dispose();
            await controller.dispose();
            await backend.incoming.close();
            await desktop.eventStream.close();
          }
        },
      );
    }
  }
}
