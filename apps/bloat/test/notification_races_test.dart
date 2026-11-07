import 'dart:async';

import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/notification_coordinator.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'notification_coordinator_test.dart'
    show NotificationTestBackend, TestDesktop;

class PreferenceDesktop extends TestDesktop {
  @override
  Future<DesktopStatus> savePreferences(NotificationPreferences value) async {
    current = DesktopStatus(permission: 'authorized', preferences: value);
    return current;
  }

  bool failClear = false;
  Future<void>? statusGate;
  @override
  Future<DesktopStatus> status() async {
    await statusGate;
    return super.status();
  }

  @override
  Future<T?> invoke<T>(String method, [Map<String, dynamic>? args]) async {
    if (method == 'clearAll' && failClear) {
      throw PlatformException(code: 'failed');
    }
    return super.invoke<T>(method, args);
  }
}

void main() {
  late NotificationTestBackend backend;
  late ChatController controller;
  late PreferenceDesktop desktop;
  late NotificationCoordinator notifications;
  setUp(() {
    backend = NotificationTestBackend();
    controller = ChatController(backend);
    desktop = PreferenceDesktop();
    notifications = NotificationCoordinator(controller, desktop: desktop);
  });
  tearDown(() async {
    await notifications.dispose();
    await controller.dispose();
    await backend.incoming.close();
    await desktop.eventStream.close();
  });

  test(
    'quit cancels coalesced alerts and suppresses new delivery until resume',
    () async {
      await notifications.start();
      void incoming(String id) => backend.incoming.add(
        IncomingMessageNotification(
          roomId: firstRoom.id,
          eventId: id,
          roomName: 'Room',
          senderId: '@peer:test',
          senderName: 'Peer',
          timestamp: DateTime.now(),
        ),
      );
      incoming('queued-before-quit');
      await notifications.pauseForQuit();
      incoming('while-quitting');
      await notifications.refresh();
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(desktop.delivered, isEmpty);
      expect(
        desktop.calls
            .where((call) => call.$1 == 'suspendNotifications')
            .last
            .$2,
        {'suspended': true},
      );
      await notifications.resumeAfterQuit();
      incoming('after-cancel');
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(desktop.delivered.single['event'], 'after-cancel');
      expect(
        desktop.calls
            .where((call) => call.$1 == 'suspendNotifications')
            .last
            .$2,
        {'suspended': false},
      );
    },
  );

  test(
    'a deferred cold open cannot override a newer manual room choice',
    () async {
      desktop.opens.add({'account': 'account-a', 'room': secondRoom.id});
      controller.rooms.value = [firstRoom];
      await notifications.start();
      await controller.selectRoom(firstRoom);
      controller.rooms.value = [firstRoom, secondRoom];
      await Future<void>.delayed(Duration.zero);
      expect(controller.selection.value?.id, firstRoom.id);
    },
  );

  test('a native action arriving after manual navigation is ignored, but a new click works', () async {
    final held = Completer<List<dynamic>>();
    desktop.delayedOpens = held.future;
    controller.rooms.value = [firstRoom, secondRoom];
    final starting = notifications.start();
    await Future<void>.delayed(Duration.zero);
    await controller.selectRoom(firstRoom);
    held.complete([
      {'account': 'account-a', 'room': secondRoom.id},
    ]);
    await starting;
    expect(controller.selection.value?.id, firstRoom.id);
    desktop.delayedOpens = null;
    desktop.opens.add({'account': 'account-a', 'room': secondRoom.id});
    desktop.eventStream.add(const NotificationActionsAvailable());
    await Future<void>.delayed(Duration.zero);
    expect(controller.selection.value?.id, secondRoom.id);
  });

  test(
    'automatic workspace restore does not cancel a cold notification open',
    () async {
      final held = Completer<List<dynamic>>();
      desktop.delayedOpens = held.future;
      controller.rooms.value = [firstRoom, secondRoom];
      final starting = notifications.start();
      await Future<void>.delayed(Duration.zero);
      await controller.selectRoom(firstRoom, userInitiated: false);
      held.complete([
        {'account': 'account-a', 'room': secondRoom.id},
      ]);
      await starting;
      expect(controller.selection.value?.id, secondRoom.id);
    },
  );

  test(
    'a click held during quit resumes without a new room snapshot',
    () async {
      controller.rooms.value = [firstRoom, secondRoom];
      await notifications.start();
      await controller.selectRoom(firstRoom);
      await controller.prepareWorkspaceShutdown();
      desktop.opens.add({'account': 'account-a', 'room': secondRoom.id});
      desktop.eventStream.add(const NotificationActionsAvailable());
      await Future<void>.delayed(Duration.zero);
      expect(controller.selection.value?.id, firstRoom.id);
      controller.cancelWorkspaceShutdown();
      notifications.resumePendingOpens();
      await Future<void>.delayed(Duration.zero);
      expect(controller.selection.value?.id, secondRoom.id);
    },
  );

  for (final laterManual in [false, true]) {
    test(
      'a new notification click during startup ${laterManual ? 'yields to later navigation' : 'can replace earlier navigation'}',
      () async {
        final gate = Completer<void>();
        desktop.statusGate = gate.future;
        controller.rooms.value = [firstRoom, secondRoom];
        final starting = notifications.start();
        await Future<void>.delayed(Duration.zero);
        await controller.selectRoom(firstRoom);
        desktop.opens.add({'account': 'account-a', 'room': secondRoom.id});
        desktop.eventStream.add(const NotificationActionsAvailable());
        if (laterManual) await controller.selectRoom(firstRoom);
        gate.complete();
        await starting;
        expect(
          controller.selection.value?.id,
          laterManual ? firstRoom.id : secondRoom.id,
        );
      },
    );
  }

  for (final refresh in [false, true]) {
    for (final mixed in [false, true]) {
      test(
        'highlight-only change drops ${mixed ? 'mixed' : 'ordinary'} pending alerts via ${refresh ? 'refresh' : 'save'}',
        () async {
          await notifications.start();
          void incoming(String id, {bool highlighted = false}) =>
              backend.incoming.add(
                IncomingMessageNotification(
                  roomId: firstRoom.id,
                  eventId: id,
                  roomName: 'Room',
                  senderId: '@peer:test',
                  senderName: 'Peer',
                  timestamp: DateTime.now(),
                  body: id,
                  highlighted: highlighted,
                ),
              );
          if (mixed) incoming(r'$old-highlight', highlighted: true);
          incoming(r'$ordinary');
          const strict = NotificationPreferences(
            enabled: true,
            mentionsOnly: true,
          );
          if (refresh) {
            desktop.current = const DesktopStatus(
              permission: 'authorized',
              preferences: strict,
            );
            await notifications.refresh();
          } else {
            await notifications.preferences(strict);
          }
          await Future<void>.delayed(const Duration(milliseconds: 450));
          expect(desktop.delivered, isEmpty);
          incoming(r'$new-highlight', highlighted: true);
          await Future<void>.delayed(const Duration(milliseconds: 450));
          expect(desktop.delivered.single['event'], r'$new-highlight');
        },
      );
    }
  }

  test(
    'notification cleanup still unbinds the account if clearing alerts fails',
    () async {
      await notifications.start();
      desktop.failClear = true;
      await expectLater(
        notifications.dispose(logout: true),
        throwsA(isA<PlatformException>()),
      );
      expect(
        desktop.calls.any(
          (call) => call.$1 == 'account' && call.$2?['id'] == null,
        ),
        isTrue,
      );
    },
  );
}
