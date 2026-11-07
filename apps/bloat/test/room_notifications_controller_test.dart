import 'dart:async';

import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/room_management_backend.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'support/room_notification_backend.dart';

void main() {
  late RoomNotificationTestBackend backend;
  late ChatController controller;
  setUp(() async {
    backend = RoomNotificationTestBackend();
    controller = ChatController(backend)..start();
    await Future<void>.delayed(Duration.zero);
  });
  tearDown(() => controller.dispose());

  test('mute is confirmed by SDK state without blocking sends or disturbing pane data', () async {
    await controller.selectRoom(firstRoom);
    controller.saveDraft(firstRoom.id, 'Keep room draft');
    final thread = conversationKey(firstRoom.id, r'$thread');
    controller.saveDraft(thread, 'Keep thread draft');
    controller.reads.remind(firstRoom.id);
    final read = controller.reads.forRoom(firstRoom.id)!.toJson();
    final generation = controller.timelineGeneration;
    backend.actionGate = Completer<void>();
    final muting = controller.setRoomMuted(firstRoom.id, true);
    final duplicate = controller.setRoomMuted(firstRoom.id, true);
    await Future<void>.delayed(Duration.zero);
    expect(backend.actions, ['mute:${firstRoom.id}:true']);
    expect(controller.roomActions.value[firstRoom.id]!.busy, isTrue);
    expect(controller.roomActions.value[firstRoom.id]!.blocksSending, isFalse);
    expect(
      controller.rooms.value.first.notificationMode,
      RoomNotificationMode.mentionsAndKeywords,
    );
    await controller.sendText(firstRoom.id, 'Send during mute');
    expect(backend.sent, ['${firstRoom.id}:Send during mute']);
    backend.actionGate!.complete();
    await Future.wait([muting, duplicate]);
    expect(
      controller.selection.value!.notificationMode,
      RoomNotificationMode.muted,
    );
    expect(controller.timelineGeneration, generation);
    expect(controller.draftFor(firstRoom.id), 'Keep room draft');
    expect(controller.draftFor(thread), 'Keep thread draft');
    expect(controller.reads.forRoom(firstRoom.id)!.toJson(), read);
    expect(controller.roomActions.value[firstRoom.id]!.blocksSending, isFalse);
    backend.publish(asRevision: 0, rooms: [firstRoom, secondRoom]);
    expect(
      controller.selection.value!.notificationMode,
      RoomNotificationMode.muted,
    );
    await controller.setRoomMuted(firstRoom.id, false);
    expect(
      controller.selection.value!.notificationMode,
      RoomNotificationMode.mentionsAndKeywords,
    );
  });

  test(
    'failed mute preserves settings and releases busy state for retry',
    () async {
      backend.failure = 'Fixture offline';
      await expectLater(
        controller.setRoomMuted(firstRoom.id, true),
        throwsA(isA<ChatFailure>()),
      );
      expect(
        controller.rooms.value.first.notificationMode,
        RoomNotificationMode.mentionsAndKeywords,
      );
      final state = controller.roomActions.value[firstRoom.id]!;
      expect(state.error, 'Fixture offline');
      expect(state.busy, isFalse);
      expect(state.blocksSending, isFalse);
      expect(
        const RoomActionState(error: 'Membership failure').blocksSending,
        isFalse,
      );
      expect(const RoomActionState(operation: 'Leaving').blocksSending, isTrue);
      backend.failure = null;
      await controller.setRoomMuted(firstRoom.id, true);
      expect(
        controller.rooms.value.first.notificationMode,
        RoomNotificationMode.muted,
      );
    },
  );

  test('different membership action is rejected while muting and a late reply preserves navigation', () async {
    await controller.selectRoom(firstRoom);
    backend.actionGate = Completer<void>();
    final muting = controller.setRoomMuted(firstRoom.id, true);
    await Future<void>.delayed(Duration.zero);
    await expectLater(
      controller.leaveRoom(firstRoom),
      throwsA(isA<ChatFailure>()),
    );
    await controller.selectRoom(secondRoom);
    backend.actionGate!.complete();
    await muting;
    expect(backend.actions, ['mute:${firstRoom.id}:true']);
    expect(controller.selection.value!.id, secondRoom.id);
    await controller.leaveRoom(firstRoom);
    expect(controller.rooms.value.map((room) => room.id), [secondRoom.id]);
  });

  test('unknown settings do not start a native change', () async {
    backend.publish(rooms: [firstRoom, secondRoom]);
    await expectLater(
      controller.setRoomMuted(firstRoom.id, true),
      throwsA(isA<ChatFailure>()),
    );
    expect(backend.actions, isEmpty);
  });

  test('pending mute never joins quit persistence work and is inert after disposal', () async {
    backend.actionGate = Completer<void>();
    final muting = controller.setRoomMuted(firstRoom.id, true);
    await Future<void>.delayed(Duration.zero);
    await controller
        .prepareWorkspaceShutdown(waitForSends: false)
        .timeout(const Duration(seconds: 1));
    controller.freezeWorkspaceForShutdown();
    await controller.dispose().timeout(const Duration(seconds: 1));
    backend.actionGate!.complete();
    await muting;
  });
}
