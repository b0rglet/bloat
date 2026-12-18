import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/notification_coordinator.dart';
import 'package:bloat/platform/desktop_services.dart';

import 'chat_controller_test.dart'
    show ControlledBackend, firstRoom, secondRoom;

class NotificationTestBackend extends ControlledBackend
    implements NotificationBackend {
  final incoming = StreamController<IncomingMessageNotification>.broadcast(
    sync: true,
  );
  final reads = <String>[];
  @override
  String get notificationAccountId => 'account-a';
  @override
  Stream<IncomingMessageNotification> watchNotifications() => incoming.stream;
  @override
  Future<void> markRoomRead(String roomId, String eventId) async {
    reads.add('$roomId|$eventId');
  }
}

class TestDesktop extends DesktopServices {
  DesktopStatus current = const DesktopStatus(
    permission: 'authorized',
    preferences: NotificationPreferences(enabled: true),
  );
  final eventStream = StreamController<DesktopEvent>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>?)>[];
  final opens = <Map<String, dynamic>>[];
  Future<List<dynamic>>? delayedOpens;
  bool failStatus = false;
  int failedOpenReads = 0;
  List<Map<String, dynamic>> get delivered => calls
      .where((call) => call.$1 == 'deliver')
      .map((call) => call.$2!)
      .toList();
  @override
  Stream<DesktopEvent> get events => eventStream.stream;
  @override
  Future<DesktopStatus> status() async {
    if (failStatus) throw PlatformException(code: 'cancelled');
    return current;
  }

  @override
  Future<bool> windowFocused() async => current.focused;

  @override
  Future<T?> invoke<T>(String method, [Map<String, dynamic>? args]) async {
    calls.add((method, args));
    if (method == 'takeOpens') {
      if (failedOpenReads > 0) {
        failedOpenReads--;
        throw PlatformException(code: 'temporarily-unavailable');
      }
      if (delayedOpens != null) return await delayedOpens as T;
      final values = List.of(opens);
      opens.clear();
      return values as T;
    }
    if (method == 'deliver') return true as T;
    return null;
  }
}

void main() {
  late NotificationTestBackend backend;
  late ChatController controller;
  late TestDesktop desktop;
  late NotificationCoordinator coordinator;
  final now = DateTime(2026, 10, 28, 12);
  IncomingMessageNotification message(
    String id, {
    String? room,
    String sender = '@someone:test',
    String senderName = 'Someone',
    DateTime? timestamp,
    bool highlighted = false,
    String? body = 'hello',
  }) => IncomingMessageNotification(
    roomId: room ?? firstRoom.id,
    eventId: id,
    roomName: 'First',
    senderId: sender,
    senderName: senderName,
    timestamp: timestamp ?? now,
    body: body,
    noisy: true,
    highlighted: highlighted,
  );
  setUp(() {
    backend = NotificationTestBackend();
    controller = ChatController(backend);
    desktop = TestDesktop();
    coordinator = NotificationCoordinator(controller, desktop: desktop);
  });
  tearDown(() async {
    await coordinator.dispose();
    await controller.dispose();
    await backend.incoming.close();
    await desktop.eventStream.close();
  });

  testWidgets(
    'an inactive account posts no verification card while a window has focus',
    (tester) async {
      await coordinator.dispose();
      var windowFocused = true;
      coordinator = NotificationCoordinator(
        controller,
        desktop: desktop,
        windowFocused: () => windowFocused,
      );
      await coordinator.start();
      const offer = DeviceVerificationOffer(
        id: 'flow-1',
        userId: '@me:test',
        deviceId: 'PHONE',
      );
      controller.verificationOffers.value = const [offer];
      expect(desktop.delivered, isEmpty);
      windowFocused = false;
      controller.verificationOffers.value = const [
        offer,
        DeviceVerificationOffer(
          id: 'flow-2',
          userId: '@me:test',
          deviceId: 'PHONE',
        ),
      ];
      expect(desktop.delivered.single['event'], endsWith('/flow-2'));
      await tester.pump(const Duration(milliseconds: 100));
    },
  );

  testWidgets(
    'a verification request posts one card while unfocused and opens its settings',
    (tester) async {
      await coordinator.dispose();
      var opened = 0;
      coordinator = NotificationCoordinator(
        controller,
        desktop: desktop,
        onVerificationRequests: () => opened++,
      );
      const target = NotificationCoordinator.verificationTarget;
      List<String?> clears() => [
        for (final call in desktop.calls)
          if (call.$1 == 'clearRoom') call.$2?['room'] as String?,
      ];
      DeviceVerificationOffer offer(String id) => DeviceVerificationOffer(
        id: id,
        userId: '@me:test',
        deviceId: 'PHONE',
      );
      await coordinator.start();
      // A card left by an earlier run is withdrawn.
      expect(clears(), [target]);
      controller.verificationOffers.value = [offer('flow-1')];
      controller.verificationOffers.value = [offer('flow-1'), offer('flow-2')];
      controller.verificationOffers.value = [offer('flow-1'), offer('flow-2')];
      // Request IDs restart with each process, so the marker carries a
      // per-process prefix that native seen-marker history cannot match.
      final markers = [
        for (final card in desktop.delivered) card['event'] as String,
      ];
      expect(markers, [
        matches(RegExp(r'^[0-9a-f]{16}/flow-1$')),
        matches(RegExp(r'^[0-9a-f]{16}/flow-2$')),
      ]);
      expect(markers[0].split('/').first, markers[1].split('/').first);
      expect(desktop.delivered, [
        for (final marker in markers)
          {
            'account': 'account-a',
            'room': target,
            'event': marker,
            'visibilityTarget': target,
            'title': 'Verification request',
            'body':
                'A verification request is waiting. Review it in Bloat within '
                'ten minutes.',
            'genericBody': 'Verification request',
            'noisy': true,
          },
      ]);
      // Focused, the sidebar shows the request instead.
      desktop.current = const DesktopStatus(
        permission: 'authorized',
        preferences: NotificationPreferences(enabled: true),
        focused: true,
      );
      desktop.eventStream.add(const DesktopFocusChanged(true));
      await tester.pump();
      controller.verificationOffers.value = [offer('flow-3')];
      expect(desktop.delivered, hasLength(2));
      controller.verificationOffers.value = const [];
      expect(clears(), [target, target]);
      coordinator.openNotification({
        'account': 'account-a',
        'room': target,
        'event': 'flow-2',
      });
      expect(opened, 1);
      expect(controller.selection.value, isNull);
      await tester.pump(const Duration(milliseconds: 100));
    },
  );

  testWidgets('notification titles fit the native UTF-8 limit', (tester) async {
    await coordinator.start();
    final asciiName = 'A' * 3072;
    backend.incoming.add(message('ascii', senderName: asciiName));
    await tester.pump(const Duration(milliseconds: 400));
    expect(desktop.delivered.single['title'], '$asciiName — First');
    final fourByteName = '😀' * 2048;
    backend.incoming.add(message('unicode', senderName: fourByteName));
    await tester.pump(const Duration(milliseconds: 400));
    expect(desktop.delivered.last['title'], fourByteName);
  });

  test('a delayed native action cannot route after logout', () async {
    final held = Completer<List<dynamic>>();
    desktop.delayedOpens = held.future;
    final starting = coordinator.start();
    await Future<void>.delayed(Duration.zero);
    await coordinator.dispose(logout: true);
    held.complete([
      {'account': 'account-a', 'room': firstRoom.id, 'event': 'late'},
    ]);
    await starting;
    controller.rooms.value = [firstRoom, secondRoom];
    expect(controller.selection.value, isNull);
    expect(desktop.calls.any((call) => call.$1 == 'clearAll'), isTrue);
    expect(
      desktop.calls.any(
        (call) => call.$1 == 'account' && call.$2?['id'] == null,
      ),
      isTrue,
    );
  });
  testWidgets(
    'startup action recovery does not suspend fresh notification delivery',
    (tester) async {
      desktop.failedOpenReads = 1;
      desktop.opens.add({
        'account': 'account-a',
        'room': firstRoom.id,
        'event': 'clicked',
      });
      controller.rooms.value = [firstRoom];
      await coordinator.start();
      expect(coordinator.notice.value, isNotNull);
      backend.incoming.add(message('fresh-during-recovery'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered, hasLength(1));
      await tester.pump(const Duration(seconds: 5));
      expect(coordinator.notice.value, isNull);
      expect(desktop.opens, isEmpty);
      expect(controller.selection.value?.id, firstRoom.id);
    },
  );
  testWidgets(
    'a focus refresh failure is contained instead of becoming an unhandled future',
    (tester) async {
      await coordinator.start();
      desktop.failStatus = true;
      desktop.eventStream.add(const DesktopFocusChanged(true));
      await tester.pump(const Duration(milliseconds: 50));
      expect(coordinator.notice.value, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Windows can submit its first toast and honors a later denial', (
    tester,
  ) async {
    desktop.current = const DesktopStatus(
      permission: 'unknown',
      preferences: NotificationPreferences(enabled: true),
    );
    await coordinator.start();
    backend.incoming.add(message('first'));
    await tester.pump(const Duration(milliseconds: 400));
    desktop.current = const DesktopStatus(
      permission: 'denied',
      preferences: NotificationPreferences(enabled: true),
    );
    await coordinator.refresh();
    backend.incoming.add(message('blocked'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(desktop.delivered.map((value) => value['event']), ['first']);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets(
    'continuous traffic delivers the latest preview within two seconds',
    (tester) async {
      await coordinator.start();
      for (var index = 0; index < 7; index++) {
        backend.incoming.add(message('busy-$index'));
        if (index < 6) await tester.pump(const Duration(milliseconds: 300));
      }
      expect(desktop.delivered, isEmpty);
      await tester.pump(const Duration(milliseconds: 200));
      expect(desktop.delivered.single['event'], 'busy-6');
      backend.incoming.add(message('next'));
      await tester.pump(const Duration(milliseconds: 350));
      expect(desktop.delivered.map((item) => item['event']), [
        'busy-6',
        'next',
      ]);
    },
  );

  testWidgets('coalesces a burst per room and drops duplicate and own events', (
    tester,
  ) async {
    await coordinator.start();
    backend.incoming.add(message('self', sender: backend.userId));
    backend.incoming.add(message('1'));
    backend.incoming.add(message('1'));
    backend.incoming.add(message('2'));
    backend.incoming.add(message('3', room: secondRoom.id));
    await tester.pump(const Duration(milliseconds: 400));
    expect(desktop.delivered.map((value) => value['event']), ['2', '3']);
    expect(desktop.delivered.first['account'], 'account-a');
    backend.incoming.add(message('2'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(desktop.delivered.length, 2);
  });

  for (final (label, timestamp) in [
    ('old', DateTime.utc(2000)),
    ('future', DateTime.utc(2100)),
  ]) {
    testWidgets('delivers an admitted event with a $label display timestamp', (
      tester,
    ) async {
      await coordinator.start();
      backend.incoming.add(message(label, timestamp: timestamp));
      // Drain this event's own bucket. A later event must not mask a drop by
      // replacing its preview during coalescing.
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.map((value) => value['event']), [label]);
      expect(desktop.delivered.single['account'], 'account-a');
    });
  }

  testWidgets(
    'selected room is quiet only while focused at the visible live end',
    (tester) async {
      desktop.current = const DesktopStatus(
        permission: 'authorized',
        focused: true,
        preferences: NotificationPreferences(enabled: true),
      );
      await coordinator.start();
      controller.selection.value = firstRoom;
      controller.viewAtLiveEnd.value = true;
      backend.incoming.add(message('read'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered, isEmpty);
      controller.viewAtLiveEnd.value = false;
      backend.incoming.add(message('scrolled'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.single['event'], 'scrolled');
      controller.viewAtLiveEnd.value = true;
      desktop.current = const DesktopStatus(
        permission: 'authorized',
        focused: false,
        preferences: NotificationPreferences(enabled: true),
      );
      desktop.eventStream.add(const DesktopFocusChanged(false));
      backend.incoming.add(message('background'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.length, 2);
    },
  );

  testWidgets(
    'rechecks focus after coalescing and uses encrypted fallback text',
    (tester) async {
      await coordinator.start();
      backend.incoming.add(message('pending'));
      controller.selection.value = firstRoom;
      controller.viewAtLiveEnd.value = true;
      desktop.current = const DesktopStatus(
        permission: 'authorized',
        focused: true,
        preferences: NotificationPreferences(enabled: true),
      );
      desktop.eventStream.add(const DesktopFocusChanged(true));
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered, isEmpty);
      backend.incoming.add(
        message('encrypted', room: secondRoom.id, body: null),
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.single['body'], 'New encrypted message');
      expect(coordinator.status.value.preferences.previews, isFalse);
    },
  );

  testWidgets(
    'permission and highlight preferences filter events without prompting',
    (tester) async {
      desktop.current = const DesktopStatus(
        permission: 'denied',
        preferences: NotificationPreferences(enabled: true),
      );
      await coordinator.start();
      backend.incoming.add(message('blocked'));
      desktop.current = const DesktopStatus(
        permission: 'authorized',
        preferences: NotificationPreferences(enabled: true, mentionsOnly: true),
      );
      await coordinator.refresh();
      backend.incoming.add(message('ordinary'));
      backend.incoming.add(message('highlight', highlighted: true));
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.single['event'], 'highlight');
      expect(
        desktop.calls.any((call) => call.$1 == 'requestNotifications'),
        isFalse,
      );
    },
  );

  testWidgets(
    'notifications never infer reads from a live-end flag; viewed events clear precisely',
    (tester) async {
      desktop.current = const DesktopStatus(
        permission: 'authorized',
        focused: true,
        preferences: NotificationPreferences(enabled: true),
      );
      await coordinator.start();
      controller.selection.value = firstRoom;
      controller.timeline.value = TimelineState(
        room: firstRoom,
        messages: [
          ChatMessage(
            id: 'row',
            eventId: r'$event',
            senderId: '@other:test',
            senderName: 'Other',
            body: 'hello',
            timestamp: now,
          ),
        ],
      );
      await tester.pump(const Duration(seconds: 1));
      expect(backend.reads, isEmpty);
      controller.viewAtLiveEnd.value = true;
      controller.conversationObscured.value = true;
      await tester.pump(const Duration(seconds: 1));
      expect(backend.reads, isEmpty);
      controller.conversationObscured.value = false;
      await tester.pump(const Duration(seconds: 1));
      expect(backend.reads, isEmpty);
      controller.reads.roomUpdate(firstRoom);
      controller.reads.timelineUpdate(
        TimelineState(
          room: firstRoom,
          messages: controller.timeline.value.messages,
          readStartKnown: true,
        ),
      );
      controller.reads.recordVisible(
        firstRoom.id,
        const MessageVisibility(r'$event', 0, 1, 1),
      );
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        desktop.calls.any(
          (call) =>
              call.$1 == 'clearEvents' &&
              (call.$2?['events'] as List).contains(r'$event'),
        ),
        isTrue,
      );
    },
  );

  testWidgets(
    'leaving clears pending and delivered alerts and ignores late room events',
    (tester) async {
      await coordinator.start();
      controller.rooms.value = [firstRoom, secondRoom];
      backend.incoming.add(message('delivered'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.length, 1);
      backend.incoming.add(message('pending'));
      controller.rooms.value = [secondRoom];
      backend.incoming.add(message('late'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.length, 1);
      expect(
        desktop.calls.any(
          (call) => call.$1 == 'clearRoom' && call.$2?['room'] == firstRoom.id,
        ),
        isTrue,
      );
      controller.rooms.value = [firstRoom, secondRoom];
      backend.incoming.add(message('rejoined'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(desktop.delivered.last['event'], 'rejoined');
    },
  );

  testWidgets(
    'cold-start notification click waits for rooms and rejects other accounts',
    (tester) async {
      desktop.opens.addAll([
        {'account': 'old-account', 'room': secondRoom.id, 'event': 'wrong'},
        {'account': 'account-a', 'room': firstRoom.id, 'event': 'target'},
      ]);
      controller.inspectorCoversMain = true;
      controller.threadSidebarOpen.value = true;
      await coordinator.start();
      expect(controller.selection.value, isNull);
      controller.rooms.value = [firstRoom, secondRoom];
      await tester.pump();
      expect(controller.selection.value?.id, firstRoom.id);
      expect(controller.notificationEvent.value, 'target');
      final subscription = controller.timelineGeneration;
      final target = ChatMessage(
        id: 'row',
        eventId: 'target',
        senderId: '@peer:test',
        senderName: 'Peer',
        body: 'Notified message',
        timestamp: now,
      );
      backend.timelines[subscription]!.add(
        TimelineBatch(
          subscriptionId: subscription,
          sequence: 0,
          messages: [target],
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));
      expect(controller.threadSidebarOpen.value, isFalse);
      expect(controller.timeline.value.isHistorical, isFalse);
      expect(controller.messageReveal.value?.eventId, 'target');
    },
  );
}
