import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';

const firstRoom = ChatRoom(id: '!first:test', name: 'First');
const secondRoom = ChatRoom(id: '!second:test', name: 'Second');

class ControlledBackend implements ChatBackend {
  final openedRooms = <String>[];
  final timelines = <int, StreamController<TimelineBatch>>{};
  final closeGates = <int, Completer<void>>{};
  Completer<void>? sendGate;
  bool failSend = false;

  @override
  String get userId => '@tester:test';
  @override
  bool get isPreview => true;
  @override
  Stream<RoomListUpdate> watchRooms() => Stream.value(
    const RoomListUpdate(
      rooms: [firstRoom, secondRoom],
      status: ConnectionStatus.online,
    ),
  );
  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) {
    openedRooms.add(roomId);
    final stream = StreamController<TimelineBatch>();
    timelines[subscriptionId] = stream;
    return stream.stream;
  }

  @override
  Future<void> closeTimeline(int subscriptionId) async {
    await closeGates[subscriptionId]?.future;
  }

  @override
  Future<void> sendText(String roomId, String body) async {
    await sendGate?.future;
    if (failSend) throw const ChatFailure('The disk is full.');
  }

  @override
  Future<void> retryMessage(String roomId, String transactionId) async {}

  @override
  Future<bool> loadEarlier(int subscriptionId) async => true;
  @override
  Future<void> logout() => shutdown();
  @override
  Future<void> shutdown() async {
    for (final stream in timelines.values) {
      unawaited(stream.close());
    }
  }
}

void main() {
  test(
    'a slow previous room selection cannot replace the latest subscription',
    () async {
      final backend = ControlledBackend();
      final controller = ChatController(backend)..start();
      backend.closeGates[0] = Completer<void>();
      final first = controller.selectRoom(firstRoom);
      await controller.selectRoom(secondRoom);
      backend.closeGates[0]!.complete();
      await first;
      expect(backend.openedRooms, [secondRoom.id]);
      expect(controller.selection.value?.id, secondRoom.id);
      await controller.dispose();
    },
  );

  test('foreign generations and old timeline sequences never overwrite current state', () async {
    final backend = ControlledBackend();
    final controller = ChatController(backend)..start();
    await controller.selectRoom(firstRoom);
    final stream = backend.timelines[1]!;
    final current = ChatMessage(
      id: 'new',
      senderId: '@a:test',
      senderName: 'A',
      body: 'Current',
      timestamp: DateTime(2026),
    );
    stream.add(
      TimelineBatch(subscriptionId: 1, sequence: 3, messages: [current]),
    );
    stream.add(
      const TimelineBatch(subscriptionId: 0, sequence: 100, messages: []),
    );
    stream.add(
      const TimelineBatch(subscriptionId: 1, sequence: 2, messages: []),
    );
    await Future<void>.delayed(Duration.zero);
    expect(controller.timeline.value.messages.single.body, 'Current');
    await controller.dispose();
  });

  test('a failed enqueue retains the draft', () async {
    final backend = ControlledBackend()..failSend = true;
    final controller = ChatController(backend);
    controller.saveDraft(firstRoom.id, 'Keep this message');
    await expectLater(
      controller.sendText(firstRoom.id, 'Keep this message'),
      throwsA(isA<ChatFailure>()),
    );
    expect(controller.draftFor(firstRoom.id), 'Keep this message');
    await controller.dispose();
  });

  test(
    'enqueue acknowledgement never clears text typed while a send was pending',
    () async {
      final backend = ControlledBackend()..sendGate = Completer<void>();
      final controller = ChatController(backend);
      controller.saveDraft(firstRoom.id, 'First message');
      final send = controller.sendText(firstRoom.id, 'First message');
      controller.saveDraft(firstRoom.id, 'New draft');
      backend.sendGate!.complete();
      await send;
      expect(controller.draftFor(firstRoom.id), 'New draft');
      await controller.dispose();
    },
  );
}
