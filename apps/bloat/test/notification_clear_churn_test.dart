import 'dart:async';

import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/notification_coordinator.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'notification_coordinator_test.dart'
    show NotificationTestBackend, TestDesktop;

const _roomId = '!clear:test';
String _mainId(int index) => '\$main$index';

class _SeededBackend extends NotificationTestBackend
    implements WorkspaceBackend {
  @override
  WorkspaceSnapshot get initialWorkspace => WorkspaceSnapshot(
    readProgress: {
      _roomId: RoomReadProgress(
        seen: _mainId(499),
        fullyRead: _mainId(499),
        viewed: List.generate(1000, (index) => '\$thread$index'),
      ),
    },
  );

  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async {}
}

class _ClearDesktop extends TestDesktop {
  bool holdClears = false;
  bool forwardNativeClears = false;
  final pendingClears = <Completer<void>>[];

  List<List<String>> get clears => calls
      .where((call) => call.$1 == 'clearEvents')
      .map((call) => List<String>.from(call.$2!['events'] as List))
      .toList();

  @override
  Future<T?> invoke<T>(String method, [Map<String, dynamic>? args]) async {
    final result = super.invoke<T>(method, args);
    if (method == 'clearEvents' && forwardNativeClears) {
      await const DesktopServices().invoke<void>(method, args);
    }
    if (method == 'clearEvents' && holdClears) {
      final reply = Completer<void>();
      pendingClears.add(reply);
      await reply.future;
    }
    return result;
  }
}

void main() {
  const nativeChannel = MethodChannel('dev.slopbot.desktop_services/methods');
  late _SeededBackend backend;
  late ChatController controller;
  late _ClearDesktop desktop;
  late NotificationCoordinator notifications;

  void window({int first = 0, int count = 500}) {
    final last = _mainId(first + count - 1);
    final room = ChatRoom(
      id: _roomId,
      name: 'Clear fixture',
      readEventId: last,
      fullyReadEventId: last,
    );
    controller.reads.timelineUpdate(
      TimelineState(
        room: room,
        readEventId: last,
        fullyReadEventId: last,
        messages: List.generate(count, (offset) {
          final id = _mainId(first + offset);
          return ChatMessage(
            id: id,
            eventId: id,
            senderId: '@peer:test',
            senderName: 'Peer',
            body: 'Fixture message',
            timestamp: DateTime(2026),
          );
        }),
      ),
    );
  }

  Future<void> refresh(WidgetTester tester) async {
    await notifications.refresh();
    await tester.pump(const Duration(milliseconds: 50));
  }

  setUp(() {
    backend = _SeededBackend();
    controller = ChatController(backend);
    desktop = _ClearDesktop();
    notifications = NotificationCoordinator(controller, desktop: desktop);
    window();
    expect(controller.reads.viewedEvents(_roomId).length, 1500);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeChannel, null);
    for (final reply in desktop.pendingClears) {
      if (!reply.isCompleted) reply.complete();
    }
    await notifications.dispose();
    await controller.dispose();
    await backend.incoming.close();
    await desktop.eventStream.close();
  });

  testWidgets('the complete viewed set is cleared only once', (tester) async {
    await notifications.start();
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      desktop.clears.single,
      unorderedEquals(controller.reads.viewedEvents(_roomId)),
    );
    for (var attempt = 0; attempt < 3; attempt++) {
      await refresh(tester);
      expect(desktop.clears, hasLength(1));
    }
    expect(desktop.delivered, isEmpty);
  });

  testWidgets(
    'Windows clears 1500 viewed events through both adapters and retries a partial failure',
    (tester) async {
      desktop.forwardNativeClears = true;
      final viewed = controller.reads.viewedEvents(_roomId);
      final first = ('account', _roomId, viewed.first);
      final last = ('account', _roomId, viewed.last);
      final unrelated = {
        ('other-account', _roomId, viewed.last),
        ('account', 'other-room', viewed.last),
        ('account', _roomId, 'unviewed'),
      };
      final delivered = {first, last, ...unrelated};
      var nativeCalls = 0, failLastBatch = true;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        nativeChannel,
        (call) async {
          expectSync(call.method, 'notifications.markViewed');
          nativeCalls++;
          final args = call.arguments as Map;
          final markers = (args['markers'] as List).cast<String>();
          // Match the native Windows admission boundary, before any read state
          // or delivered cards change. The app fixture contains 1,500 markers.
          if (markers.length > 1000) {
            throw PlatformException(code: 'limit');
          }
          if (failLastBatch && markers.contains(viewed.last)) {
            failLastBatch = false;
            throw PlatformException(code: 'failed');
          }
          final owner = args['scope'] ?? 'account';
          delivered.removeWhere(
            (card) =>
                card.$1 == owner &&
                card.$2 == args['target'] &&
                markers.contains(card.$3),
          );
          return null;
        },
      );
      await notifications.start();
      await tester.pump(const Duration(milliseconds: 50));
      expect(delivered, isNot(contains(first)));
      expect(delivered, contains(last));
      expect(desktop.clears, hasLength(1));
      await refresh(tester);
      expect(delivered, unorderedEquals(unrelated));
      expect(desktop.clears, hasLength(2));
      final completedCalls = nativeCalls;
      await refresh(tester);
      expect(nativeCalls, completedCalls);
      expect(desktop.clears, hasLength(2));
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets('a new viewed event clears only its new marker', (tester) async {
    await notifications.start();
    await tester.pump(const Duration(milliseconds: 50));
    window(first: 1);
    await refresh(tester);
    expect(desktop.clears, hasLength(2));
    expect(desktop.clears.last, [_mainId(500)]);
    await refresh(tester);
    expect(desktop.clears, hasLength(2));
  });

  testWidgets('pending clears deduplicate and failed clears can retry', (
    tester,
  ) async {
    desktop.holdClears = true;
    await notifications.start();
    await tester.pump(const Duration(milliseconds: 50));
    final original = controller.reads.viewedEvents(_roomId);
    expect(desktop.clears.single, unorderedEquals(original));
    await refresh(tester);
    await refresh(tester);
    expect(desktop.clears, hasLength(1));

    desktop.holdClears = false;
    desktop.pendingClears.single.completeError(
      PlatformException(code: 'clear-failed'),
    );
    await tester.pump();
    await refresh(tester);
    expect(desktop.clears, hasLength(2));
    expect(desktop.clears.last, unorderedEquals(original));
    await refresh(tester);
    expect(desktop.clears, hasLength(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('an old failure cannot erase a newer clear of a reappearing ID', (
    tester,
  ) async {
    desktop.holdClears = true;
    await notifications.start();
    await tester.pump(const Duration(milliseconds: 50));
    final original = controller.reads.viewedEvents(_roomId);

    // Drop an implicit window ID without changing the durable read anchors,
    // then bring it back. Its old acknowledgment must have been pruned.
    desktop.holdClears = false;
    window(first: 1, count: 499);
    await refresh(tester);
    expect(desktop.clears, hasLength(1));
    window();
    await refresh(tester);
    expect(desktop.clears, hasLength(2));
    expect(desktop.clears.last, [_mainId(0)]);

    desktop.pendingClears.single.completeError(
      PlatformException(code: 'old-clear-failed'),
    );
    await tester.pump();
    await refresh(tester);
    expect(desktop.clears, hasLength(3));
    expect(
      desktop.clears.last,
      unorderedEquals(original.where((id) => id != _mainId(0))),
    );
    await refresh(tester);
    expect(desktop.clears, hasLength(3));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'forgetting a room isolates its pending clear from a later visit',
    (tester) async {
      desktop.holdClears = true;
      await notifications.start();
      await tester.pump(const Duration(milliseconds: 50));
      controller.reads.forget(_roomId);
      await refresh(tester);
      expect(controller.reads.progress, isEmpty);
      expect(desktop.clears, hasLength(1));

      desktop.holdClears = false;
      window();
      await refresh(tester);
      expect(controller.reads.viewedEvents(_roomId).length, 500);
      expect(desktop.clears, hasLength(2));
      expect(desktop.clears.last, unorderedEquals(List.generate(500, _mainId)));

      desktop.pendingClears.single.completeError(
        PlatformException(code: 'forgotten-room-clear-failed'),
      );
      await tester.pump();
      await refresh(tester);
      expect(desktop.clears, hasLength(2));
      expect(tester.takeException(), isNull);
    },
  );
}
