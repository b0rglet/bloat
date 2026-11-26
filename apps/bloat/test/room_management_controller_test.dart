import 'dart:async';

import 'package:bloat/core/thread_backend.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';

import 'support/room_backend.dart';
import 'chat_controller_test.dart' show firstRoom, secondRoom;

void main() {
  late RoomTestBackend backend;
  late ChatController controller;
  setUp(() async {
    backend = RoomTestBackend();
    controller = ChatController(backend)..start();
    await Future<void>.delayed(Duration.zero);
  });
  tearDown(() => controller.dispose());
  test(
    'identical syncs preserve the sidebar and the selected timeline',
    () async {
      await controller.selectRoom(firstRoom);
      await Future<void>.delayed(Duration.zero);
      final list = controller.rooms.value;
      final timeline = controller.timeline.value;
      final invites = controller.invitations.value;
      final copy = firstRoom.withReadCounts(
        unread: 0,
        notifications: 0,
        mentions: 0,
        reminder: false,
      );
      backend.publish(rooms: [copy, secondRoom]);
      expect(controller.rooms.value, same(list));
      expect(controller.timeline.value, same(timeline));
      expect(controller.invitations.value, same(invites));
      backend.publish(
        rooms: [
          copy,
          secondRoom.withReadCounts(
            unread: 2,
            notifications: 1,
            mentions: 0,
            reminder: false,
          ),
        ],
      );
      expect(controller.rooms.value.last.unreadCount, 2);
      expect(controller.timeline.value, same(timeline));
    },
  );
  test(
    'concurrent room joins and DMs coalesce only identical destinations',
    () async {
      backend.actionGate = Completer<void>();
      final actions = [
        controller.startDirectMessage('@a:test'),
        controller.startDirectMessage('@b:test'),
        controller.startDirectMessage(' @a:test '),
        controller.joinRoom('#one:test'),
        controller.joinRoom('#two:test'),
        controller.joinRoom(' #two:test '),
      ];
      await Future<void>.delayed(Duration.zero);
      final submitted = [...backend.actions];
      backend.actionGate!.complete();
      await Future.wait(actions);
      expect(submitted, [
        'dm:@a:test',
        'dm:@b:test',
        'join:#one:test',
        'join:#two:test',
      ]);
      expect(controller.roomActions.value, isEmpty);
    },
  );
  test('invitations never open a timeline until explicitly accepted', () async {
    await controller.selectInvitation(incomingInvite);
    expect(controller.selection.value, isNull);
    expect(controller.timeline.value.room, isNull);
    expect(controller.invitation.value?.id, incomingInvite.id);
    expect(backend.openedRooms, isEmpty);
    await controller.acceptInvitation(incomingInvite);
    expect(controller.invitations.value, isEmpty);
    expect(controller.selection.value?.id, incomingInvite.id);
    expect(controller.selection.value?.encrypted, isTrue);
    expect(backend.openedRooms, [incomingInvite.id]);
  });
  test(
    'a failed action preserves the invitation and exposes a retryable error',
    () async {
      await controller.selectInvitation(incomingInvite);
      backend.failure = 'Local server unavailable';
      await expectLater(
        controller.acceptInvitation(incomingInvite),
        throwsA(isA<ChatFailure>()),
      );
      expect(controller.invitation.value?.id, incomingInvite.id);
      expect(controller.invitations.value, [incomingInvite]);
      expect(
        controller.roomActions.value[incomingInvite.id]?.error,
        'Local server unavailable',
      );
      backend.failure = null;
      await controller.acceptInvitation(incomingInvite);
      expect(controller.selection.value?.id, incomingInvite.id);
    },
  );
  test('double acceptance sends one request; late completion cannot steal another room', () async {
    await controller.selectInvitation(incomingInvite);
    backend.actionGate = Completer<void>();
    final first = controller.acceptInvitation(incomingInvite);
    final second = controller.acceptInvitation(incomingInvite);
    await Future<void>.delayed(Duration.zero);
    expect(backend.actions, ['accept:${incomingInvite.id}']);
    await controller.selectRoom(secondRoom);
    backend.actionGate!.complete();
    await Future.wait([first, second]);
    expect(controller.selection.value?.id, secondRoom.id);
  });
  test(
    'decline clears the invitation without opening its message history',
    () async {
      await controller.selectInvitation(incomingInvite);
      await controller.declineInvitation(incomingInvite);
      expect(controller.invitations.value, isEmpty);
      expect(controller.invitation.value, isNull);
      expect(controller.timeline.value.room, isNull);
      expect(backend.openedRooms, isEmpty);
    },
  );
  test('stale membership snapshots cannot undo a completed leave', () async {
    await controller.selectRoom(firstRoom);
    controller.saveDraft(firstRoom.id, 'Discard on confirmed leave');
    final thread = conversationKey(firstRoom.id, r'$root');
    controller.saveDraft(thread, 'Thread draft');
    controller.recordThreadRead(firstRoom.id, r'$root', r'$reply');
    await controller.leaveRoom(firstRoom);
    backend.publish(asRevision: 0, rooms: [firstRoom, secondRoom]);
    expect(controller.rooms.value.map((room) => room.id), [secondRoom.id]);
    expect(controller.selection.value, isNull);
    expect(controller.workspace.selectedRoomId, isNull);
    expect(controller.draftFor(firstRoom.id), isEmpty);
    expect(controller.draftFor(thread), isEmpty);
    expect(controller.threadReads.value, isEmpty);
  });
  test('a failed leave retains the draft and a later leave cannot close a different room', () async {
    await controller.selectRoom(firstRoom);
    controller.saveDraft(firstRoom.id, 'Keep me');
    final thread = conversationKey(firstRoom.id, r'$root');
    controller.saveDraft(thread, 'Keep the thread');
    backend.failure = 'Room has queued messages';
    await expectLater(
      controller.leaveRoom(firstRoom),
      throwsA(isA<ChatFailure>()),
    );
    expect(controller.draftFor(firstRoom.id), 'Keep me');
    expect(controller.draftFor(thread), 'Keep the thread');
    expect(controller.selection.value?.id, firstRoom.id);
    backend.failure = null;
    backend.actionGate = Completer<void>();
    final leaving = controller.leaveRoom(firstRoom);
    await controller.selectRoom(secondRoom);
    backend.actionGate!.complete();
    await leaving;
    expect(controller.selection.value?.id, secondRoom.id);
    expect(controller.workspace.selectedRoomId, secondRoom.id);
  });
  test('joining and starting DMs select the SDK result and external departures close it', () async {
    await controller.startDirectMessage('@peer:test');
    expect(controller.selection.value?.id, directRoom.id);
    await controller.joinRoom('#public:test');
    expect(backend.actions, ['dm:@peer:test', 'join:#public:test']);
    backend.publish(rooms: [], invitations: []);
    expect(controller.selection.value, isNull);
    expect(controller.timeline.value.room, isNull);
  });
  test('nested dialogs stay obscured and release safely after the controller closes', () async {
    final outer = controller.obscureConversation(),
        inner = controller.obscureConversation();
    outer();
    expect(controller.conversationObscured.value, isTrue);
    inner();
    expect(controller.conversationObscured.value, isFalse);
    inner();
    expect(controller.conversationObscured.value, isFalse);
    final release = controller.obscureConversation();
    await controller.dispose();
    release();
  });
}
