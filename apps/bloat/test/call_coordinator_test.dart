import 'dart:async';

import 'package:bloat/core/call_backend.dart';
import 'package:bloat/core/call_coordinator.dart';
import 'package:bloat/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

class FakeJoinedCall implements JoinedCall {
  FakeJoinedCall(this.roomId);
  final String roomId;
  final controller = StreamController<CallSnapshot>.broadcast();
  final microphone = <bool>[];
  Completer<void>? microphoneGate;
  bool failMicrophone = false;
  int leaves = 0;
  int disposals = 0;
  Completer<void>? leaveGate;

  @override
  Stream<CallSnapshot> get updates => controller.stream;

  @override
  Future<void> setMicrophone(bool on) async {
    microphone.add(on);
    await microphoneGate?.future;
    if (failMicrophone) {
      throw const ChatFailure('Could not turn off the microphone.');
    }
  }

  @override
  Future<void> leave() async {
    leaves++;
    await leaveGate?.future;
  }

  @override
  void dispose() => disposals++;
}

class FakeCallBackend implements CallBackend {
  bool canJoin = true;
  final joins = <String>[];
  final calls = <FakeJoinedCall>[];
  final rooms = <String, StreamController<List<String>>>{};
  Completer<void>? joinGate;
  ChatFailure? joinFailure;

  @override
  bool get canJoinCalls => canJoin;

  @override
  Stream<List<String>> watchRoomCall(String roomId) =>
      rooms.putIfAbsent(roomId, StreamController.broadcast).stream;

  @override
  Future<JoinedCall> joinCall(String roomId) async {
    joins.add(roomId);
    await joinGate?.future;
    final failure = joinFailure;
    if (failure != null) throw failure;
    final call = FakeJoinedCall(roomId);
    calls.add(call);
    return call;
  }
}

CallSnapshot connected({
  bool microphone = true,
  bool speaking = false,
  List<CallParticipantView> participants = const [],
}) => CallSnapshot(
  connection: CallConnection.connected,
  microphone: microphone,
  speaking: speaking,
  participants: participants,
);

void main() {
  late FakeCallBackend backend;
  late CallCoordinator calls;

  setUp(() {
    backend = FakeCallBackend();
    calls = CallCoordinator(backend);
  });
  tearDown(() => calls.dispose());

  test('joining shows the call joining, then its updates', () async {
    final joining = calls.join('!a:test');
    expect(calls.active.value?.roomId, '!a:test');
    expect(calls.active.value?.snapshot.connection, CallConnection.connecting);
    await joining;
    backend.calls.single.controller.add(connected(speaking: true));
    await pumpEventQueue();
    expect(calls.active.value?.snapshot.connection, CallConnection.connected);
    expect(calls.active.value?.snapshot.speaking, isTrue);
  });

  test('the microphone changes once at a time and reports failures', () async {
    await calls.join('!a:test');
    final call = backend.calls.single;
    call.microphoneGate = Completer<void>();
    final change = calls.setMicrophone(false);
    expect(calls.active.value?.changingMicrophone, isTrue);
    await calls.setMicrophone(false);
    expect(call.microphone, [false], reason: 'a second change waits');
    call.failMicrophone = true;
    call.microphoneGate!.complete();
    await change;
    expect(calls.active.value?.changingMicrophone, isFalse);
    expect(calls.failure.value?.roomId, '!a:test');
    expect(calls.failure.value?.message, 'Could not turn off the microphone.');
  });

  test('leaving clears the call at once and releases it', () async {
    await calls.join('!a:test');
    final call = backend.calls.single;
    await calls.leave();
    expect(calls.active.value, isNull);
    expect(call.leaves, 1);
    expect(call.disposals, 1);
    // Updates from the left call no longer show.
    call.controller.add(connected());
    await pumpEventQueue();
    expect(calls.active.value, isNull);
  });

  test('joining another room leaves the current call first', () async {
    await calls.join('!a:test');
    await calls.join('!b:test');
    expect(backend.calls.first.leaves, 1);
    expect(backend.calls.first.disposals, 1);
    expect(calls.active.value?.roomId, '!b:test');
    expect(backend.joins, ['!a:test', '!b:test']);
  });

  test('joining a room again waits until its last call has left', () async {
    await calls.join('!a:test');
    final first = backend.calls.single;
    first.leaveGate = Completer<void>();
    final leaving = calls.leave();
    final joining = calls.join('!a:test');
    expect(calls.active.value?.snapshot.connection, CallConnection.connecting);
    await pumpEventQueue();
    expect(backend.joins, ['!a:test'], reason: 'the old leave is under way');
    first.leaveGate!.complete();
    await leaving;
    await joining;
    expect(backend.joins, ['!a:test', '!a:test']);
    expect(calls.active.value?.roomId, '!a:test');
  });

  test('another room joins without waiting for a leave', () async {
    await calls.join('!a:test');
    backend.calls.single.leaveGate = Completer<void>();
    await calls.join('!b:test');
    expect(backend.joins, ['!a:test', '!b:test']);
    backend.calls.first.leaveGate!.complete();
  });

  test('errors other than core failures get a plain message', () async {
    await calls.join('!a:test');
    backend.calls.single.controller.addError(
      const FormatException('Unknown call phase.'),
    );
    await pumpEventQueue();
    expect(
      calls.failure.value?.message,
      'The connection to the call was lost.',
    );
  });

  test('joining the same room again does nothing', () async {
    await calls.join('!a:test');
    await calls.join('!a:test');
    expect(backend.joins, ['!a:test']);
  });

  test('a failed join says why, for its room', () async {
    backend.joinFailure = const ChatFailure(
      'This room does not let you join calls.',
    );
    await calls.join('!a:test');
    expect(calls.active.value, isNull);
    expect(calls.failure.value?.roomId, '!a:test');
    expect(
      calls.failure.value?.message,
      'This room does not let you join calls.',
    );
    calls.dismissFailure();
    expect(calls.failure.value, isNull);
  });

  test(
    'a call left while joining is released when the join completes',
    () async {
      backend.joinGate = Completer<void>();
      final joining = calls.join('!a:test');
      await pumpEventQueue();
      await calls.leave();
      expect(calls.active.value, isNull);
      backend.joinGate!.complete();
      await joining;
      await pumpEventQueue();
      expect(backend.calls.single.leaves, 1);
      expect(backend.calls.single.disposals, 1);
      expect(calls.active.value, isNull);
    },
  );

  test('joining again waits for a call that failed to leave', () async {
    await calls.join('!a:test');
    final first = backend.calls.single;
    first.leaveGate = Completer<void>();
    first.controller.addError(const ChatFailure('The call failed.'));
    await pumpEventQueue();
    expect(calls.failure.value?.message, 'The call failed.');
    expect(first.leaves, 1);
    final joining = calls.join('!a:test');
    await pumpEventQueue();
    expect(backend.joins, ['!a:test'], reason: 'the failed call is leaving');
    first.leaveGate!.complete();
    await joining;
    expect(backend.joins, ['!a:test', '!a:test']);
    expect(first.disposals, 1);
  });

  test('a call that ends unasked says why', () async {
    await calls.join('!a:test');
    final call = backend.calls.single;
    call.controller.add(
      const CallSnapshot(
        connection: CallConnection.ended,
        microphone: true,
        speaking: false,
        participants: [],
        endedReason: 'The connection to the call was lost.',
      ),
    );
    await pumpEventQueue();
    expect(calls.active.value, isNull);
    expect(call.leaves, 1);
    expect(call.disposals, 1);
    expect(
      calls.failure.value?.message,
      'The connection to the call was lost.',
    );
  });

  test('a call that ends without a reason leaves no message', () async {
    await calls.join('!a:test');
    await backend.calls.single.controller.close();
    await pumpEventQueue();
    expect(calls.active.value, isNull);
    expect(calls.failure.value, isNull);
  });

  test('closing the account releases its call', () async {
    await calls.join('!a:test');
    final call = backend.calls.single;
    calls.dispose();
    expect(call.disposals, 1);
    // Disposing twice is harmless.
    calls.dispose();
    calls = CallCoordinator(backend);
  });

  test('devices that cannot join calls never join', () async {
    backend.canJoin = false;
    await calls.join('!a:test');
    expect(backend.joins, isEmpty);
    expect(calls.active.value, isNull);
  });
}
