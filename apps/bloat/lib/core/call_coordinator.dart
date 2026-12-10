import 'dart:async';

import 'package:flutter/foundation.dart';

import 'call_backend.dart';
import 'models.dart';

/// The call this account is in, as the interface shows it.
@immutable
class ActiveCall {
  const ActiveCall({
    required this.roomId,
    required this.snapshot,
    this.changingMicrophone = false,
    this.changingCamera = false,
    this.changingScreen = false,
  });

  final String roomId;
  final CallSnapshot snapshot;

  /// A microphone change has been asked for and has not finished.
  final bool changingMicrophone;

  /// A camera change has been asked for and has not finished.
  final bool changingCamera;

  /// A screen sharing change (including the picker) has not finished.
  final bool changingScreen;

  ActiveCall copyWith({
    CallSnapshot? snapshot,
    bool? changingMicrophone,
    bool? changingCamera,
    bool? changingScreen,
  }) => ActiveCall(
    roomId: roomId,
    snapshot: snapshot ?? this.snapshot,
    changingMicrophone: changingMicrophone ?? this.changingMicrophone,
    changingCamera: changingCamera ?? this.changingCamera,
    changingScreen: changingScreen ?? this.changingScreen,
  );
}

/// Why a call could not be joined or changed, or ended unasked.
@immutable
class CallFailure {
  const CallFailure(this.roomId, this.message);
  final String roomId;
  final String message;
}

/// One account's calls: at most one joined at a time. Joining another room's
/// call leaves the current one first.
class CallCoordinator {
  CallCoordinator(this._backend);

  final CallBackend _backend;

  /// The joined (or joining) call, if any.
  final active = ValueNotifier<ActiveCall?>(null);

  /// Why the last join or change failed, or why a call ended unasked, until
  /// the next join or [dismissFailure].
  final failure = ValueNotifier<CallFailure?>(null);

  JoinedCall? _call;
  String? _callRoom;
  StreamSubscription<CallSnapshot>? _updates;

  /// Leaves still under way, by room: joining a room again waits for its
  /// leave, so the old membership's removal cannot land after the new one.
  final _leaving = <String, Future<void>>{};
  int _generation = 0;
  bool _disposed = false;

  bool get canJoin => _backend.canJoinCalls;

  /// The users in [roomId]'s call, oldest first, as it changes.
  Stream<List<String>> watchRoom(String roomId) =>
      _backend.watchRoomCall(roomId);

  Future<void> join(String roomId) async {
    if (_disposed || !canJoin || active.value?.roomId == roomId) return;
    // The current call leaves in the background; the interface shows the
    // new one joining at once.
    final previousRoom = _callRoom;
    final previous = _detach();
    final generation = _generation;
    failure.value = null;
    active.value = ActiveCall(roomId: roomId, snapshot: CallSnapshot.joining);
    if (previous != null) unawaited(_release(previousRoom!, previous));
    final JoinedCall call;
    try {
      final leaving = _leaving[roomId];
      if (leaving != null) await leaving;
      if (generation != _generation || _disposed) return;
      call = await _backend.joinCall(roomId);
    } catch (error) {
      if (generation == _generation && !_disposed) {
        active.value = null;
        failure.value = CallFailure(
          roomId,
          _describe(error, 'Could not join the call.'),
        );
      }
      return;
    }
    if (generation != _generation || _disposed) {
      // Left (or closed) while joining: leave it, so that joining this room
      // again waits for that.
      if (_disposed) {
        call.dispose();
      } else {
        unawaited(_release(roomId, call));
      }
      return;
    }
    _call = call;
    _callRoom = roomId;
    _updates = call.updates.listen(
      (snapshot) {
        if (generation != _generation) return;
        if (snapshot.connection == CallConnection.ended) {
          _ended(roomId, snapshot.endedReason);
        } else {
          final notice = snapshot.notice;
          if (notice != null && notice != active.value?.snapshot.notice) {
            failure.value = CallFailure(roomId, notice);
          }
          active.value = active.value?.copyWith(snapshot: snapshot);
        }
      },
      onError: (Object error) {
        if (generation == _generation) {
          _ended(
            roomId,
            _describe(error, 'The connection to the call was lost.'),
          );
        }
      },
      onDone: () {
        if (generation == _generation) _ended(roomId, null);
      },
    );
  }

  Future<void> setMicrophone(bool on) async {
    final call = _call, current = active.value;
    if (call == null || current == null || current.changingMicrophone) return;
    final generation = _generation;
    active.value = current.copyWith(changingMicrophone: true);
    try {
      await call.setMicrophone(on);
    } catch (error) {
      if (generation == _generation && !_disposed) {
        failure.value = CallFailure(
          current.roomId,
          _describe(
            error,
            on
                ? 'Could not turn on the microphone.'
                : 'Could not turn off the microphone.',
          ),
        );
      }
    } finally {
      if (generation == _generation && !_disposed) {
        active.value = active.value?.copyWith(changingMicrophone: false);
      }
    }
  }

  /// Turns the camera on or off; one change at a time.
  Future<void> setCamera(bool on) async {
    final call = _call, current = active.value;
    if (call == null || current == null || current.changingCamera) return;
    final generation = _generation;
    active.value = current.copyWith(changingCamera: true);
    try {
      await call.setCamera(on);
    } catch (error) {
      if (generation == _generation && !_disposed) {
        failure.value = CallFailure(
          current.roomId,
          _describe(
            error,
            on
                ? 'Could not turn on the camera.'
                : 'Could not turn off the camera.',
          ),
        );
      }
    } finally {
      if (generation == _generation && !_disposed) {
        active.value = active.value?.copyWith(changingCamera: false);
      }
    }
  }

  /// Picks a window or display in the system's picker and previews it on
  /// this device only.
  Future<void> previewScreen() => _changeScreen(
    (call) => call.previewScreen(),
    'Could not share your screen.',
  );

  /// Sends the previewed screen to the call.
  Future<void> shareScreen() => _changeScreen(
    (call) => call.shareScreen(),
    'Could not share your screen.',
  );

  /// Stops sharing or previewing the screen.
  Future<void> stopScreen() => _changeScreen(
    (call) => call.stopScreen(),
    'Could not stop sharing your screen.',
  );

  Future<void> _changeScreen(
    Future<void> Function(JoinedCall call) change,
    String fallback,
  ) async {
    final call = _call, current = active.value;
    if (call == null || current == null || current.changingScreen) return;
    final generation = _generation;
    active.value = current.copyWith(changingScreen: true);
    try {
      await change(call);
    } catch (error) {
      if (generation == _generation && !_disposed) {
        failure.value = CallFailure(current.roomId, _describe(error, fallback));
      }
    } finally {
      if (generation == _generation && !_disposed) {
        active.value = active.value?.copyWith(changingScreen: false);
      }
    }
  }

  /// Shows this device's previewed or shared screen.
  Stream<CallVideoSize> showOwnScreen(int sinkAddress) =>
      _call?.showOwnScreen(sinkAddress) ?? const Stream.empty();

  /// Shows a participant's video of the current call in the texture whose
  /// sink is at [sinkAddress]; ends at once without a call.
  Stream<CallVideoSize> showVideo(
    CallParticipantView participant,
    CallVideoSource source,
    int sinkAddress,
  ) =>
      _call?.showVideo(
        userId: participant.userId,
        deviceId: participant.deviceId,
        source: source,
        sinkAddress: sinkAddress,
      ) ??
      const Stream.empty();

  /// Shows this device's camera in the current call, as it is sent.
  Stream<CallVideoSize> showOwnCamera(int sinkAddress) =>
      _call?.showOwnCamera(sinkAddress) ?? const Stream.empty();

  /// Leaves the current call. The interface shows it left at once; the
  /// membership ends in the background.
  Future<void> leave() async {
    if (_disposed) return;
    final room = _callRoom;
    final call = _detach();
    active.value = null;
    if (call != null) await _release(room!, call);
  }

  Future<void> _release(String roomId, JoinedCall call) {
    Future<void> release() async {
      try {
        await call.leave();
      } catch (_) {
        // Releasing the call below leaves it too.
      } finally {
        call.dispose();
      }
    }

    final future = release();
    _leaving[roomId] = future;
    return future.whenComplete(() {
      if (identical(_leaving[roomId], future)) _leaving.remove(roomId);
    });
  }

  void _ended(String roomId, String? reason) {
    // A call that ended has left already; one that failed is left here, and
    // joining this room again waits for that.
    final call = _detach();
    if (call != null) unawaited(_release(roomId, call));
    active.value = null;
    if (reason != null) failure.value = CallFailure(roomId, reason);
  }

  void dismissFailure() {
    if (!_disposed) failure.value = null;
  }

  JoinedCall? _detach() {
    ++_generation;
    final call = _call;
    _call = null;
    _callRoom = null;
    final updates = _updates;
    _updates = null;
    unawaited(updates?.cancel());
    return call;
  }

  void dispose() {
    if (_disposed) return;
    _detach()?.dispose();
    _disposed = true;
    active.dispose();
    failure.dispose();
  }

  /// Core failures explain themselves; anything else gets [fallback].
  static String _describe(Object error, String fallback) =>
      error is ChatFailure && error.message.isNotEmpty
      ? error.message
      : fallback;
}
