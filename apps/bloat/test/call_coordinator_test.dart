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
  final camera = <bool>[];
  Completer<void>? cameraGate;
  bool failCamera = false;

  /// Screen changes asked for: preview, share or stop.
  final screen = <String>[];
  Completer<bool>? pick;

  /// Each video shown: who, which, the sink, and its sizes.
  final shown =
      <
        ({
          String? user,
          String? device,
          CallVideoSource source,
          int sink,
          StreamController<CallVideoSize> sizes,
        })
      >[];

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
  Future<void> setCamera(bool on) async {
    camera.add(on);
    await cameraGate?.future;
    if (failCamera) throw const ChatFailure('Could not turn on the camera.');
  }

  Stream<CallVideoSize> _show(
    String? user,
    String? device,
    CallVideoSource source,
    int sink,
  ) {
    final sizes = StreamController<CallVideoSize>();
    shown.add((
      user: user,
      device: device,
      source: source,
      sink: sink,
      sizes: sizes,
    ));
    return sizes.stream;
  }

  @override
  Stream<CallVideoSize> showVideo({
    required String userId,
    required String deviceId,
    required CallVideoSource source,
    required int sinkAddress,
  }) => _show(userId, deviceId, source, sinkAddress);

  @override
  Stream<CallVideoSize> showOwnCamera(int sinkAddress) =>
      _show(null, null, CallVideoSource.camera, sinkAddress);

  @override
  Future<bool> previewScreen() async {
    screen.add('preview');
    return await pick?.future ?? true;
  }

  @override
  Future<void> shareScreen() async => screen.add('share');

  @override
  Future<void> stopScreen() async => screen.add('stop');

  @override
  Stream<CallVideoSize> showOwnScreen(int sinkAddress) =>
      _show(null, null, CallVideoSource.screen, sinkAddress);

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

  test('the camera changes once at a time and reports failures', () async {
    await calls.join('!a:test');
    final call = backend.calls.single;
    call.cameraGate = Completer<void>();
    final change = calls.setCamera(true);
    expect(calls.active.value?.changingCamera, isTrue);
    await calls.setCamera(true);
    expect(call.camera, [true], reason: 'a second change waits');
    call.failCamera = true;
    call.cameraGate!.complete();
    await change;
    expect(calls.active.value?.changingCamera, isFalse);
    expect(calls.failure.value?.message, 'Could not turn on the camera.');
  });

  test('screen changes run one at a time', () async {
    await calls.join('!a:test');
    final call = backend.calls.single;
    call.pick = Completer<bool>();
    final picking = calls.previewScreen();
    expect(calls.active.value?.changingScreen, isTrue);
    await calls.stopScreen();
    expect(call.screen, ['preview'], reason: 'the picker is open');
    call.pick!.complete(false);
    await picking;
    expect(calls.active.value?.changingScreen, isFalse);
    expect(calls.failure.value, isNull, reason: 'cancelling is no failure');
    await calls.shareScreen();
    await calls.stopScreen();
    expect(call.screen, ['preview', 'share', 'stop']);
  });

  test('a notice from the call is shown once', () async {
    await calls.join('!a:test');
    final call = backend.calls.single;
    const notice = 'Your camera stopped sending video.';
    call.controller.add(
      const CallSnapshot(
        connection: CallConnection.connected,
        microphone: true,
        speaking: false,
        participants: [],
        notice: notice,
      ),
    );
    await pumpEventQueue();
    expect(calls.failure.value?.message, notice);
    calls.dismissFailure();
    call.controller.add(
      const CallSnapshot(
        connection: CallConnection.connected,
        microphone: false,
        speaking: false,
        participants: [],
        notice: notice,
      ),
    );
    await pumpEventQueue();
    expect(calls.failure.value, isNull, reason: 'the same notice again');
  });

  test('videos are shown from the current call only', () async {
    const participant = CallParticipantView(
      userId: '@b:test',
      deviceId: 'B',
      connected: true,
      speaking: false,
      microphone: true,
      camera: true,
    );
    expect(
      await calls.showVideo(participant, CallVideoSource.camera, 8).toList(),
      isEmpty,
      reason: 'no call yet',
    );
    await calls.join('!a:test');
    final call = backend.calls.single;
    final sizes = <CallVideoSize>[];
    final remote = calls
        .showVideo(participant, CallVideoSource.camera, 16)
        .listen(sizes.add);
    final own = calls.showOwnCamera(24).listen((_) {});
    expect(
      [
        for (final shown in call.shown)
          (shown.user, shown.device, shown.source, shown.sink),
      ],
      [
        ('@b:test', 'B', CallVideoSource.camera, 16),
        (null, null, CallVideoSource.camera, 24),
      ],
    );
    call.shown.first.sizes.add(const CallVideoSize(1280, 720));
    await pumpEventQueue();
    expect(sizes.single.aspectRatio, 1280 / 720);
    await remote.cancel();
    await own.cancel();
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
